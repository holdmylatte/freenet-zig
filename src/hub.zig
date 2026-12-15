//! The Hub: a long-running native program's connections to its node, by role. Native only.
//!
//! - **D** carries the app's delegate calls and its own get, put and update, one in flight, in
//!   the order made. Replies carry no request id, so any timeout on D closes D (a late reply
//!   could otherwise answer the next request) and a new D re-registers the app's delegates
//!   before anything else. A request in flight when D is lost fails (`connection`) and is
//!   never sent again: the app decides. Requests made while D is down wait for the new D up to
//!   their own timeout.
//! - **P** carries `probe`s, gets of contracts that may be missing: several in flight, matched
//!   by contract; one that times out leaves an orphan (its late answer is dropped) and an
//!   error naming nothing closes P, which holds no subscriptions.
//! - **S1..Sk** carry the follows (`follow`, `hold`): Subscribes and the Follower's own gets,
//!   up to 8 in flight each, matched by the contract their answers name, at most
//!   `max_per_subscription_connection` contracts each (the node refuses a connection's 501st:
//!   `MAX_SUBSCRIPTIONS_PER_CLIENT`; a refusal marks the S full and the follow moves to
//!   another). A keyed timeout leaves an orphan and never closes the S; only an error naming
//!   nothing closes it, and its follows subscribe again on the new connection with a catch-up
//!   get. The node has no Unsubscribe for clients (freenet 0.2.173): a forgotten follow still
//!   counts on its S until that S reconnects. Closing an S on purpose to shed them (recycling) is
//!   the one part not built: `Options.recycle` is its seam.
//!
//! One reader thread per connection appends what it reads to one list (a mutex held only to
//! append) and never blocks on the app; everything else (matching, merging, timers,
//! reconnects, writes) runs on the app's thread inside `next`, which the app calls in a loop:
//!
//!     var hub = try Hub.init(gpa, io, .{ .port = 7509, .auth_token = token });
//!     defer hub.deinit();
//!     try hub.registerDelegate(delegate_wasm, params);
//!     const t = try hub.send(key, params, "status", 30_000);
//!     while (hub.next(null)) |ev| {
//!         defer ev.deinit(gpa);
//!         switch (ev) { .answer => |a| ..., .changed => |c| ..., else => {} }
//!     }
//!
//! `gpa` must be thread-safe (reader threads allocate the messages they read).
//!
//! The node's delegate backoff (freenet 0.2.173): every delegate error on a connection makes
//! the node refuse that connection's next requests to the same delegate for a while; such a
//! refusal is a failure of kind `rate_limited` with `retry_after_ms`. The Hub never retries a
//! request on its own: an app that loops on a failing call keeps itself refused.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const client = @import("client.zig");
const types = @import("types.zig");
const follow_mod = @import("follow.zig");

pub const Merger = follow_mod.Merger;
pub const Contract = follow_mod.Contract;
pub const Follower = follow_mod.Follower;

pub const Role = enum { d, p, s };
/// Names a request made on D or P; its `answer` event carries it.
pub const Ticket = u64;
/// Names a follow (`follow`, `hold`).
pub const Follow = u32;

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 7509,
    /// An app grant's token (`grants.zig`): every connection sends it.
    auth_token: ?[]const u8 = null,
    /// The WebSocket handshake's limit.
    connect_timeout_ms: u32 = 10_000,
    /// A Subscribe's limit on S (the node may look for the contract on the network: up to
    /// 120 s), and a follow's get's.
    subscribe_timeout_ms: u32 = 120_000,
    /// How long a timed-out request's contract is kept to drop its late answer (S and P).
    orphan_ms: u32 = 120_000,
    /// Contracts subscribed on one S at most, below the node's 500.
    max_per_subscription_connection: u32 = 400,
    subscribes_in_flight: u8 = 8,
    probes_in_flight: u8 = 6,
    /// A connection the node sent nothing on for this long is closed (the node pings every
    /// 30 s).
    silence_ms: u32 = 75_000,
    /// A followed copy is replaced by a whole read this often (the node's pushes are lossy).
    full_read_ms: u32 = 3_600_000,
    /// A follow whose Subscribe failed this many times in a row is reported lost.
    follow_lost_after: u8 = 5,
    /// Reconnects: at once, then every `reconnect_fast_ms` for `reconnect_fast_for_ms`, then
    /// doubling up to `reconnect_max_ms`.
    reconnect_fast_ms: u32 = 1_000,
    reconnect_fast_for_ms: u32 = 120_000,
    reconnect_max_ms: u32 = 10_000,
    /// `closeWindow`: how long before the slot's end a non-delegate request still on D makes
    /// the Hub drop D, so the app's slot-end delegate call goes out on a fresh one.
    slot_end_margin_ms: u32 = 1_000,
    /// Recycling's seam, not built: called with an S more than half of whose subscriptions
    /// are unwanted (and holding no waking follow inside the close window's last 60 s); it
    /// would open a new S, move the wanted follows, and close the old one (`closeS`). Null:
    /// nothing is recycled, and an S sheds its unwanted subscriptions only when it reconnects.
    recycle: ?*const fn (h: *Hub, s: u16) void = null,
};

/// Why a request failed.
pub const Failure = struct {
    kind: Kind,
    /// What the node said, whole (e.g. "OperationError: execution error, cause …"), or the
    /// Hub's own words for a timeout or a lost connection. Owned.
    node_text: []u8,
    /// The delegate's or contract's own words without the node's wrapping, when the node
    /// wrapped them; else the same as `node_text`. Owned.
    cause: []u8,
    /// The network's or the node's state, not a refusal of the request: asking later may work.
    transient: bool,
    /// `rate_limited`: what the node said to wait.
    retry_after_ms: ?u64 = null,

    pub const Kind = enum {
        /// The node refused or failed it (`node_text`).
        node,
        /// No answer in time (on D, the D was closed and reopened).
        timeout,
        /// The connection was lost with the request in flight: it is never sent again.
        connection,
        /// The node's delegate backoff (freenet 0.2.173): ask again after `retry_after_ms`.
        rate_limited,
        /// The node refused the app grant (4401): no connection is made again.
        grant_invalid,
        /// The node won't take a grant on this connection (4403): a setup error.
        grant_not_usable,
    };

    fn deinit(f: Failure, gpa: Allocator) void {
        gpa.free(f.node_text);
        gpa.free(f.cause);
    }
};

/// A request's result.
pub const Answer = union(enum) {
    /// `get` and `probe`: the state, or null when the node doesn't have the contract. Owned.
    state: ?[]u8,
    put,
    /// `update`: the new summary. Owned.
    updated: []u8,
    registered,
    /// `send`: what the delegate sent back.
    delegate: client.DelegateReply,
    failure: Failure,
};

pub const Why = enum { closed, timeout, silent, slot_end, keyless_error, write_failed, grant_invalid, grant_not_usable, grant_unavailable, refused, shutdown };

pub const Event = union(enum) {
    answer: struct { ticket: Ticket, result: Answer },
    /// The follow's copy moved (`copy`). `catch_up`: by the read after a reconnect.
    changed: struct { follow: Follow, catch_up: bool },
    /// Its Subscribe failed `follow_lost_after` times in a row; it is no longer tried.
    follow_lost: Follow,
    connection: struct { role: Role, index: u16, up: bool, why: ?Why },

    pub fn deinit(e: Event, gpa: Allocator) void {
        switch (e) {
            .answer => |a| switch (a.result) {
                .state => |s| if (s) |b| gpa.free(b),
                .updated => |b| gpa.free(b),
                .delegate => |r| r.deinit(gpa),
                .failure => |f| f.deinit(gpa),
                .put, .registered => {},
            },
            else => {},
        }
    }
};

pub const FollowOptions = struct {
    /// The shortest time between two Subscribes with a new summary.
    resubscribe_ms: u32 = 0,
    /// To the head of its S's queue (the app's current close).
    first: bool = false,
    /// The app wakes on its changes; an S holding one isn't
    /// recycled inside the close window's last 60 s.
    wakes: bool = true,
};

/// One S, as `counts` reports it.
pub const Count = struct {
    up: bool,
    /// Follows and holds placed on it (wanted or not, until it reconnects).
    assigned: u32,
    /// Of those, subscribed and wanted.
    live: u32,
    /// Forgotten but still subscribed on the node (no Unsubscribe).
    unwanted: u32,
    /// The node refused it a subscription for its cap.
    full: bool,
};

const Op = union(enum) {
    get: types.ContractInstanceId,
    put: struct { wasm: []u8, parameters: []u8, state: []u8, id: types.ContractInstanceId },
    update: struct { id: types.ContractInstanceId, code_hash: types.CodeHash, delta: []u8 },
    register: struct { wasm: []u8, parameters: []u8, key: types.DelegateKey },
    message: struct { key: types.DelegateKey, parameters: []u8, payload: []u8 },

    fn deinit(op: Op, gpa: Allocator) void {
        switch (op) {
            .get => {},
            .put => |p| {
                gpa.free(p.wasm);
                gpa.free(p.parameters);
                gpa.free(p.state);
            },
            .update => |u| gpa.free(u.delta),
            .register => |r| {
                gpa.free(r.wasm);
                gpa.free(r.parameters);
            },
            .message => |m| {
                gpa.free(m.parameters);
                gpa.free(m.payload);
            },
        }
    }

    fn encode(op: *const Op, r: *client.Request) void {
        switch (op.*) {
            .get => |id| r.get(id),
            .put => |p| r.put(p.wasm, p.parameters, p.state, false),
            .update => |u| r.update(u.id, u.code_hash, u.delta),
            .register => |g| r.registerDelegate(g.wasm, g.parameters),
            .message => |m| r.delegateMessage(m.key, m.parameters, m.payload),
        }
    }

    /// Whether `res` answers this request (D has one in flight: any failure does).
    fn answeredBy(op: *const Op, res: client.Client.Response) bool {
        return switch (res) {
            .failure => true,
            .get => |g| op.* == .get and std.mem.eql(u8, &g.key.id, &op.get),
            .not_found => |id| op.* == .get and std.mem.eql(u8, &id, &op.get),
            .put => |k| op.* == .put and std.mem.eql(u8, &k.id, &op.put.id),
            .updated => |u| (op.* == .update and std.mem.eql(u8, &u.key.id, &op.update.id)) or
                (op.* == .put and std.mem.eql(u8, &u.key.id, &op.put.id)),
            .ok => op.* == .register,
            .delegate => |d| (op.* == .register and std.mem.eql(u8, &d.key, &op.register.key.key)) or
                (op.* == .message and std.mem.eql(u8, &d.key, &op.message.key.key)),
            .subscribed, .notification, .other => false,
        };
    }

    fn isDelegate(op: *const Op) bool {
        return op.* == .message or op.* == .register;
    }
};

const DReq = struct {
    ticket: Ticket,
    op: Op,
    timeout_ms: u32,
    queued_at: i64,
    sent_at: ?i64 = null,
    /// A re-registration the Hub made itself: no event.
    internal: bool = false,
};

const PReq = struct { ticket: Ticket, id: types.ContractInstanceId, timeout_ms: u32, queued_at: i64, sent_at: i64 = 0 };

const SOp = struct { follow: Follow, id: types.ContractInstanceId, kind: enum { get, subscribe }, deadline: i64 };

const Orphan = struct { id: types.ContractInstanceId, until: i64 };

const Conn = struct {
    role: Role,
    index: u16,
    cl: ?*client.Client = null,
    reader: ?Io.Future(void) = null,
    /// Bumped each time the connection closes: what its old reader read is dropped.
    gen: u32 = 0,
    up: bool = false,
    /// A grant refusal: never connected again.
    stopped: bool = false,
    down_since: i64 = 0,
    next_try: i64 = 0,
    tries: u32 = 0,
    frames: u64 = 0,
    heard: i64 = 0,
    // S
    assigned: u32 = 0,
    unwanted: u32 = 0,
    full: bool = false,
    ops: std.ArrayList(SOp) = .empty,
    // P
    probes: std.ArrayList(PReq) = .empty,
    // S and P
    orphans: std.ArrayList(Orphan) = .empty,
};

const Raw = struct {
    conn: *Conn,
    gen: u32,
    what: union(enum) {
        msg: []u8,
        closed: struct { err: anyerror, code: ?u16 },
    },
};

const Phase = enum { need_get, need_subscribe, live, lost };

const FollowRec = struct {
    follower: Follower,
    wanted: bool = true,
    hold: bool = false,
    first: bool = false,
    wakes: bool = true,
    phase: Phase = .need_get,
    s: ?u16 = null,
    op_in_flight: bool = false,
    /// A get is wanted while live (a failed merge, a related update, a catch-up).
    get_wanted: bool = false,
    /// The next get's result is a catch-up after a reconnect.
    catch_up: bool = false,
    /// The first state was told (`changed`).
    told: bool = false,
    /// Why the get in flight was sent.
    get_why: enum { first, refresh, catch_up, full } = .first,
    failures: u8 = 0,
    /// Gets the node answered "not there" in a row (never counted as failures).
    absent: u8 = 0,
    retry_at: i64 = 0,
    last_full: i64 = 0,
};

pub const Hub = struct {
    gpa: Allocator,
    io: Io,
    options: Options,
    host: []u8,
    token: ?[]u8,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    raw: std.ArrayList(Raw) = .empty,
    /// `interrupt`: the next (or a waiting) `next` returns null at once. Under `mutex`.
    interrupted: bool = false,

    events: std.ArrayList(Event) = .empty,
    events_head: usize = 0,
    next_ticket: Ticket = 1,

    d: *Conn,
    p: *Conn,
    s: std.ArrayList(*Conn) = .empty,

    d_queue: std.ArrayList(DReq) = .empty,
    d_flight: ?DReq = null,
    /// The registered delegates, registered again first on every new D.
    delegates: std.ArrayList(struct { wasm: []u8, parameters: []u8 }) = .empty,
    /// `closeWindow`: when D is dropped if a non-delegate request is still on it (monotonic ms).
    d_drop_at: ?i64 = null,

    p_queue: std.ArrayList(PReq) = .empty,

    follows: std.ArrayList(FollowRec) = .empty,
    by_id: std.AutoHashMapUnmanaged(types.ContractInstanceId, Follow) = .empty,
    mergers: std.AutoHashMapUnmanaged(types.CodeHash, Merger) = .empty,
    /// `closeWindow`'s slot end (monotonic ms).
    window_end: ?i64 = null,
    /// A grant refusal on any connection: every connection stops (one token for all).
    grant_refused: ?Failure.Kind = null,
    last_liveness: i64 = 0,

    /// Hourly reads whose state differed from the copy (the node's pushes are lossy).
    full_read_differences: u64 = 0,
    /// Late answers dropped (orphans).
    late_dropped: u64 = 0,
    /// Tests: the order of a connection's close steps.
    close_log: if (builtin.is_test) std.ArrayList(u8) else void = if (builtin.is_test) .empty else {},

    pub fn init(gpa: Allocator, io: Io, options: Options) !*Hub {
        const h = try gpa.create(Hub);
        errdefer gpa.destroy(h);
        const host = try gpa.dupe(u8, options.host);
        errdefer gpa.free(host);
        const token = if (options.auth_token) |t| try gpa.dupe(u8, t) else null;
        errdefer if (token) |t| gpa.free(t);
        const d = try gpa.create(Conn);
        errdefer gpa.destroy(d);
        const p = try gpa.create(Conn);
        const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
        d.* = .{ .role = .d, .index = 0, .down_since = t0 };
        p.* = .{ .role = .p, .index = 0, .down_since = t0 };
        h.* = .{ .gpa = gpa, .io = io, .options = options, .host = host, .token = token, .d = d, .p = p };
        h.options.host = host;
        h.options.auth_token = token;
        return h;
    }

    pub fn deinit(h: *Hub) void {
        const gpa = h.gpa;
        h.closeConn(h.d, .shutdown, false);
        h.closeConn(h.p, .shutdown, false);
        for (h.s.items) |c| h.closeConn(c, .shutdown, false);
        h.drainRaw();
        h.raw.deinit(gpa);
        for (h.events.items[h.events_head..]) |e| e.deinit(gpa);
        h.events.deinit(gpa);
        if (h.d_flight) |r| r.op.deinit(gpa);
        for (h.d_queue.items) |r| r.op.deinit(gpa);
        h.d_queue.deinit(gpa);
        for (h.delegates.items) |r| {
            gpa.free(r.wasm);
            gpa.free(r.parameters);
        }
        h.delegates.deinit(gpa);
        h.p_queue.deinit(gpa);
        for (h.follows.items) |*f| f.follower.deinit();
        h.follows.deinit(gpa);
        h.by_id.deinit(gpa);
        h.mergers.deinit(gpa);
        for ([_]*Conn{ h.d, h.p }) |c| freeConn(gpa, c);
        for (h.s.items) |c| freeConn(gpa, c);
        h.s.deinit(gpa);
        if (builtin.is_test) h.close_log.deinit(gpa);
        gpa.free(h.host);
        if (h.token) |t| gpa.free(t);
        gpa.destroy(h);
    }

    fn freeConn(gpa: Allocator, c: *Conn) void {
        c.ops.deinit(gpa);
        c.probes.deinit(gpa);
        c.orphans.deinit(gpa);
        gpa.destroy(c);
    }

    // ---- the clock ----

    /// The monotonic clock, in ms (timers run on it).
    pub fn now(h: *const Hub) i64 {
        return Io.Timestamp.now(h.io, .awake).toMilliseconds();
    }

    /// The wall clock, in Unix ms.
    pub fn wallNow(h: *const Hub) i64 {
        return Io.Timestamp.now(h.io, .real).toMilliseconds();
    }

    // ---- D ----

    /// Registers the delegate on D: `answer` `.registered`. The Hub keeps a copy and registers
    /// it again, first, on every new D (those registrations make no event).
    pub fn registerDelegate(h: *Hub, wasm: []const u8, parameters: []const u8) !Ticket {
        const w = try h.gpa.dupe(u8, wasm);
        errdefer h.gpa.free(w);
        const p = try h.gpa.dupe(u8, parameters);
        errdefer h.gpa.free(p);
        try h.delegates.append(h.gpa, .{ .wasm = w, .parameters = p });
        errdefer _ = h.delegates.pop();
        const w2 = try h.gpa.dupe(u8, wasm);
        errdefer h.gpa.free(w2);
        const p2 = try h.gpa.dupe(u8, parameters);
        return h.queueD(.{ .register = .{ .wasm = w2, .parameters = p2, .key = types.delegateKey(wasm, parameters) } }, h.options.connect_timeout_ms + 20_000);
    }

    /// A message to the delegate `key` on D: its replies come as an `answer` (`.delegate`).
    pub fn send(h: *Hub, key: types.DelegateKey, parameters: []const u8, payload: []const u8, timeout_ms: u32) !Ticket {
        const p = try h.gpa.dupe(u8, parameters);
        errdefer h.gpa.free(p);
        const m = try h.gpa.dupe(u8, payload);
        errdefer h.gpa.free(m);
        return h.queueD(.{ .message = .{ .key = key, .parameters = p, .payload = m } }, timeout_ms);
    }

    /// The contract's state on D: `answer` `.state` (null: the node lacks it).
    pub fn get(h: *Hub, id: types.ContractInstanceId, timeout_ms: u32) !Ticket {
        return h.queueD(.{ .get = id }, timeout_ms);
    }

    /// Puts (or merges) a state on D: `answer` `.put`.
    pub fn put(h: *Hub, wasm: []const u8, parameters: []const u8, state: []const u8, timeout_ms: u32) !Ticket {
        const w = try h.gpa.dupe(u8, wasm);
        errdefer h.gpa.free(w);
        const p = try h.gpa.dupe(u8, parameters);
        errdefer h.gpa.free(p);
        const s = try h.gpa.dupe(u8, state);
        errdefer h.gpa.free(s);
        return h.queueD(.{ .put = .{ .wasm = w, .parameters = p, .state = s, .id = types.contractInstanceId(wasm, parameters) } }, timeout_ms);
    }

    /// Sends a delta on D: `answer` `.updated` (the new summary).
    pub fn update(h: *Hub, c: Contract, delta: []const u8, timeout_ms: u32) !Ticket {
        const d = try h.gpa.dupe(u8, delta);
        errdefer h.gpa.free(d);
        return h.queueD(.{ .update = .{ .id = c.id(), .code_hash = c.code_hash, .delta = d } }, timeout_ms);
    }

    /// The app's next deadline (the slot's end, wall-clock Unix ms): a non-delegate request
    /// still on D `slot_end_margin_ms` before it makes the Hub drop D (it fails as a timeout)
    /// so the delegate call at the slot's end isn't queued behind it.
    pub fn closeWindow(h: *Hub, ends_wall_ms: i64) void {
        const in = ends_wall_ms - h.wallNow();
        h.window_end = h.now() + in;
        h.d_drop_at = h.now() + in - h.options.slot_end_margin_ms;
    }

    fn queueD(h: *Hub, op: Op, timeout_ms: u32) !Ticket {
        errdefer op.deinit(h.gpa);
        const t = h.next_ticket;
        if (h.grant_refused) |kind| {
            op.deinit(h.gpa);
            h.next_ticket += 1;
            try h.fail(t, kind, "the node refused the app grant", false, null);
            return t;
        }
        try h.d_queue.append(h.gpa, .{ .ticket = t, .op = op, .timeout_ms = timeout_ms, .queued_at = h.now() });
        h.next_ticket += 1;
        h.pumpD();
        return t;
    }

    /// Queues a re-registration of `delegates[i]` at `at` in the queue.
    fn queueRegistration(h: *Hub, i: usize, at: usize) !void {
        const reg = h.delegates.items[i];
        const w = try h.gpa.dupe(u8, reg.wasm);
        errdefer h.gpa.free(w);
        const p = try h.gpa.dupe(u8, reg.parameters);
        errdefer h.gpa.free(p);
        const req: DReq = .{ .ticket = 0, .internal = true, .timeout_ms = h.options.connect_timeout_ms + 20_000, .queued_at = h.now(), .op = .{ .register = .{ .wasm = w, .parameters = p, .key = types.delegateKey(reg.wasm, reg.parameters) } } };
        try h.d_queue.insert(h.gpa, at, req);
    }

    fn pumpD(h: *Hub) void {
        if (h.d_flight != null) return;
        if (!h.d.up) return h.wantConnect(h.d);
        if (h.d_queue.items.len == 0) return;
        var req = h.d_queue.orderedRemove(0);
        const now_ms = h.now();
        req.sent_at = now_ms;
        h.d_flight = req;
        const flight = &h.d_flight.?;
        var r: client.Request = .{};
        flight.op.encode(&r);
        h.d.cl.?.writeMessage(r.parts(), deadlineIn(h.io, req.timeout_ms)) catch {
            const lost = h.d_flight.?;
            h.d_flight = null;
            h.finishD(lost, .{ .failure = h.failure(.connection, "the connection to the node broke while sending", true) });
            h.closeConn(h.d, .write_failed, true);
        };
    }

    fn finishD(h: *Hub, req: DReq, result: Answer) void {
        if (req.internal) { // a re-registration: messages will tell whether the delegate answers
            Event.deinit(.{ .answer = .{ .ticket = 0, .result = result } }, h.gpa);
        } else h.emit(.{ .answer = .{ .ticket = req.ticket, .result = result } });
        req.op.deinit(h.gpa);
    }

    fn onD(h: *Hub, msg: []const u8) void {
        const res = client.decodeMessage(msg) catch return;
        const flight = if (h.d_flight) |*f| f else return;
        if (!flight.op.answeredBy(res)) return;
        const req = flight.*;
        h.d_flight = null;
        const result: Answer = switch (res) {
            .failure => |f| if (req.op == .get and f.isNotFound(req.op.get)) .{ .state = null } else .{ .failure = h.nodeFailure(f) },
            .get => |g| .{ .state = h.gpa.dupe(u8, g.state) catch return h.finishD(req, .{ .failure = h.failure(.node, "out of memory", true) }) },
            .not_found => .{ .state = null },
            .put => .put,
            .updated => |u| if (req.op == .put) .put else .{ .updated = h.gpa.dupe(u8, u.summary) catch return h.finishD(req, .{ .failure = h.failure(.node, "out of memory", true) }) },
            .ok => .registered,
            .delegate => |d| if (req.op == .register) .registered else .{ .delegate = client.DelegateReply.decode(h.gpa, d.values) catch return h.finishD(req, .{ .failure = h.failure(.node, "the delegate's reply doesn't decode", false) }) },
            else => unreachable,
        };
        h.finishD(req, result);
        h.pumpD();
    }

    // ---- P ----

    /// A get on P, for a contract that may be missing: `answer` `.state`.
    pub fn probe(h: *Hub, id: types.ContractInstanceId, timeout_ms: u32) !Ticket {
        const t = h.next_ticket;
        h.next_ticket += 1;
        if (h.grant_refused) |kind| {
            try h.fail(t, kind, "the node refused the app grant", false, null);
            return t;
        }
        try h.p_queue.append(h.gpa, .{ .ticket = t, .id = id, .timeout_ms = timeout_ms, .queued_at = h.now() });
        h.pumpP();
        return t;
    }

    fn pumpP(h: *Hub) void {
        if (h.p_queue.items.len == 0) return;
        if (!h.p.up) return h.wantConnect(h.p);
        while (h.p_queue.items.len > 0 and h.p.probes.items.len < h.options.probes_in_flight) {
            var req = h.p_queue.orderedRemove(0);
            req.sent_at = h.now();
            var r: client.Request = .{};
            r.get(req.id);
            h.p.cl.?.writeMessage(r.parts(), deadlineIn(h.io, req.timeout_ms)) catch {
                h.emit(.{ .answer = .{ .ticket = req.ticket, .result = .{ .failure = h.failure(.connection, "the connection to the node broke while sending", true) } } });
                h.closeConn(h.p, .write_failed, true);
                return;
            };
            h.p.probes.append(h.gpa, req) catch {
                h.emit(.{ .answer = .{ .ticket = req.ticket, .result = .{ .failure = h.failure(.node, "out of memory", true) } } });
            };
        }
    }

    fn onP(h: *Hub, msg: []const u8) void {
        const res = client.decodeMessage(msg) catch return;
        const id: ?types.ContractInstanceId = switch (res) {
            .get => |g| g.key.id,
            .not_found => |i| i,
            .failure => |f| blk: {
                for (h.p.probes.items) |q| if (f.names(q.id)) break :blk q.id;
                for (h.p.orphans.items) |o| if (f.names(o.id)) break :blk o.id;
                break :blk null;
            },
            else => return,
        };
        const which = id orelse { // an error naming nothing: it could be any probe's
            h.failAllProbes("the node failed a request without saying which");
            h.closeConn(h.p, .keyless_error, true);
            return;
        };
        for (h.p.probes.items, 0..) |q, i| if (std.mem.eql(u8, &q.id, &which)) {
            _ = h.p.probes.orderedRemove(i);
            const result: Answer = switch (res) {
                .get => |g| .{ .state = h.gpa.dupe(u8, g.state) catch null },
                .not_found => .{ .state = null },
                .failure => |f| if (f.isNotFound(which)) .{ .state = null } else .{ .failure = h.nodeFailure(f) },
                else => unreachable,
            };
            h.emit(.{ .answer = .{ .ticket = q.ticket, .result = result } });
            h.pumpP();
            return;
        };
        h.late_dropped += 1; // an orphan's late answer, or nobody's
    }

    fn failAllProbes(h: *Hub, why: []const u8) void {
        for (h.p.probes.items) |q| h.emit(.{ .answer = .{ .ticket = q.ticket, .result = .{ .failure = h.failure(.connection, why, true) } } });
        h.p.probes.clearRetainingCapacity();
    }

    // ---- S: follows ----

    /// Links the merge and summary for contracts with this code hash (their follows keep a
    /// copy merged by deltas); a code hash with none is followed by whole reads.
    pub fn link(h: *Hub, code_hash: types.CodeHash, merger: Merger) !void {
        try h.mergers.put(h.gpa, code_hash, merger);
    }

    /// Follows the contract: returns at once; its copy (`copy`) is null until the first state,
    /// then each change is a `changed` event. Following a followed contract again returns the
    /// same follow (`first` and a shorter `resubscribe_ms` count).
    pub fn follow(h: *Hub, c: Contract, opts: FollowOptions) !Follow {
        return h.addFollow(c, opts, false);
    }

    /// Keeps the contract subscribed (so the node keeps it) without a copy: its pushes are
    /// dropped; resubscribed last after a reconnect.
    pub fn hold(h: *Hub, c: Contract) !Follow {
        return h.addFollow(c, .{ .wakes = false }, true);
    }

    fn addFollow(h: *Hub, c: Contract, opts: FollowOptions, hold_only: bool) !Follow {
        const id = c.id();
        if (h.by_id.get(id)) |f| {
            const rec = &h.follows.items[f];
            if (!rec.wanted) {
                rec.wanted = true;
                if (rec.s) |s| h.s.items[s].unwanted -|= 1;
                rec.phase = .need_get;
                rec.told = false;
                rec.failures = 0;
                rec.retry_at = 0;
            }
            if (!hold_only and rec.hold) rec.hold = false;
            rec.first = rec.first or opts.first;
            rec.wakes = rec.wakes or opts.wakes;
            rec.follower.resubscribe_ms = @min(rec.follower.resubscribe_ms, opts.resubscribe_ms);
            if (rec.phase == .lost) {
                rec.phase = .need_get;
                rec.failures = 0;
            }
            h.pumpS();
            return f;
        }
        const merger: ?Merger = if (hold_only) null else h.mergers.get(c.code_hash);
        var follower = try Follower.init(h.gpa, c, merger, opts.resubscribe_ms);
        errdefer follower.deinit();
        const f: Follow = @intCast(h.follows.items.len);
        try h.by_id.put(h.gpa, id, f);
        errdefer _ = h.by_id.remove(id);
        try h.follows.append(h.gpa, .{
            .follower = follower,
            .hold = hold_only,
            .first = opts.first,
            .wakes = opts.wakes,
            // a hold needs the contract cached too: a get first
            .phase = .need_get,
        });
        h.pumpS();
        return f;
    }

    /// Stops a follow or hold: its pushes are dropped and its copy freed. The node keeps the
    /// subscription until its S reconnects (no Unsubscribe).
    pub fn forget(h: *Hub, f: Follow) void {
        const rec = &h.follows.items[f];
        if (!rec.wanted) return;
        rec.wanted = false;
        rec.follower.clear();
        if (rec.s) |s| h.s.items[s].unwanted += 1;
    }

    /// The follow's copy, lent: valid until the next `next` call. Null until its first state.
    pub fn copy(h: *const Hub, f: Follow) ?[]const u8 {
        return h.follows.items[f].follower.copy();
    }

    /// Each S's subscriptions (the recycling's input).
    pub fn counts(h: *const Hub, out: []Count) []Count {
        const n = @min(out.len, h.s.items.len);
        for (h.s.items[0..n], out[0..n]) |c, *o| o.* = .{ .up = c.up, .assigned = c.assigned, .live = 0, .unwanted = c.unwanted, .full = c.full };
        for (h.follows.items) |rec| if (rec.wanted and rec.phase == .live) if (rec.s) |s| if (s < n) {
            out[s].live += 1;
        };
        return out[0..n];
    }

    fn assign(h: *Hub, f: Follow) !u16 {
        const rec = &h.follows.items[f];
        if (rec.s) |s| return s;
        var best: ?u16 = null;
        for (h.s.items, 0..) |c, i| {
            if (c.full or c.stopped or c.assigned >= h.options.max_per_subscription_connection) continue;
            if (best == null or c.assigned < h.s.items[best.?].assigned) best = @intCast(i);
        }
        const s = best orelse blk: {
            const c = try h.gpa.create(Conn);
            errdefer h.gpa.destroy(c);
            c.* = .{ .role = .s, .index = @intCast(h.s.items.len), .down_since = h.now() };
            try h.s.append(h.gpa, c);
            break :blk c.index;
        };
        rec.s = s;
        h.s.items[s].assigned += 1;
        return s;
    }

    fn unassign(h: *Hub, f: Follow) void {
        const rec = &h.follows.items[f];
        const s = rec.s orelse return;
        const c = h.s.items[s];
        c.assigned -|= 1;
        if (!rec.wanted) c.unwanted -|= 1;
        rec.s = null;
    }

    /// Sends what the follows need, follows before holds, `first` ones first.
    fn pumpS(h: *Hub) void {
        if (h.grant_refused != null) return;
        const now_ms = h.now();
        for (0..3) |pass| {
            for (h.follows.items, 0..) |*rec, i| {
                if (!rec.wanted or rec.op_in_flight or rec.phase == .lost) continue;
                const in_pass: usize = if (rec.hold) 2 else if (rec.first) 0 else 1;
                if (in_pass != pass) continue;
                if (now_ms < rec.retry_at) continue;
                const kind = h.opFor(rec, now_ms) orelse continue;
                const s = h.assign(@intCast(i)) catch return;
                const c = h.s.items[s];
                if (!c.up) {
                    h.wantConnect(c);
                    continue;
                }
                if (c.ops.items.len >= h.options.subscribes_in_flight) continue;
                h.sendS(c, @intCast(i), kind, now_ms);
            }
        }
    }

    fn opFor(h: *Hub, rec: *FollowRec, now_ms: i64) ?@FieldType(SOp, "kind") {
        return switch (rec.phase) {
            .need_get => .get,
            .need_subscribe => .subscribe,
            .live => if (rec.hold)
                null
            else if (rec.get_wanted)
                .get
            else switch (rec.follower.subscribeDue(now_ms)) {
                .now => .subscribe,
                else => if (now_ms - rec.last_full >= h.options.full_read_ms) .get else null,
            },
            .lost => null,
        };
    }

    fn sendS(h: *Hub, c: *Conn, f: Follow, kind: @FieldType(SOp, "kind"), now_ms: i64) void {
        const rec = &h.follows.items[f];
        var r: client.Request = .{};
        switch (kind) {
            .get => r.get(rec.follower.id),
            .subscribe => r.subscribe(rec.follower.id, if (rec.hold) null else rec.follower.summary),
        }
        c.cl.?.writeMessage(r.parts(), deadlineIn(h.io, h.options.subscribe_timeout_ms)) catch {
            h.closeConn(c, .write_failed, true);
            return;
        };
        if (kind == .subscribe) rec.follower.sent(now_ms);
        if (kind == .get) {
            rec.get_why = if (rec.catch_up) .catch_up else if (rec.phase != .live) .first else if (rec.get_wanted) .refresh else .full;
            rec.get_wanted = false;
        }
        c.ops.append(h.gpa, .{ .follow = f, .id = rec.follower.id, .kind = kind, .deadline = now_ms + h.options.subscribe_timeout_ms }) catch {
            h.closeConn(c, .write_failed, true); // can't match its answer: start that S over
            return;
        };
        rec.op_in_flight = true;
    }

    fn onS(h: *Hub, c: *Conn, msg: []const u8) void {
        const res = client.decodeMessage(msg) catch return;
        switch (res) {
            .notification => |n| return h.onPush(c, n),
            .get, .not_found, .subscribed, .failure => {},
            else => return,
        }
        const id: ?types.ContractInstanceId = switch (res) {
            .get => |g| g.key.id,
            .not_found => |i| i,
            .subscribed => |s| s.key.id,
            .failure => |fl| blk: {
                for (c.ops.items) |op| if (fl.names(op.id)) break :blk op.id;
                for (c.orphans.items) |o| if (fl.names(o.id)) break :blk o.id;
                break :blk null;
            },
            else => unreachable,
        };
        const which = id orelse { // names nothing: could be any of the ops in flight
            h.restartS(c, .keyless_error);
            return;
        };
        const i = for (c.ops.items, 0..) |op, k| {
            if (std.mem.eql(u8, &op.id, &which)) break k;
        } else {
            h.late_dropped += 1;
            return;
        };
        const op = c.ops.orderedRemove(i);
        const rec = &h.follows.items[op.follow];
        rec.op_in_flight = false;
        if (!rec.wanted) return h.pumpS();
        const now_ms = h.now();
        switch (op.kind) {
            .get => switch (res) {
                .get => |g| h.gotState(op.follow, g.state, now_ms),
                .not_found => h.notThere(op.follow, now_ms),
                .failure => |fl| if (fl.isNotFound(which)) h.notThere(op.follow, now_ms) else h.followFailed(op.follow, now_ms),
                else => {},
            },
            .subscribe => switch (res) {
                .subscribed => |s| if (s.subscribed) {
                    if (rec.phase != .live) rec.failures = 0;
                    if (rec.phase == .need_subscribe and rec.catch_up and !rec.hold) rec.get_wanted = true; // what changed while the S was down
                    rec.phase = .live;
                    if (rec.last_full == 0) rec.last_full = now_ms;
                } else h.followFailed(op.follow, now_ms),
                .failure => |fl| {
                    if (std.ascii.findIgnoreCase(fl.cause, "subscription limit") != null) {
                        // the node's per-connection cap: this S is full; this follow and every
                        // one waiting on it move to another
                        c.full = true;
                        h.unassign(op.follow);
                        for (h.follows.items, 0..) |*other, k| {
                            if (other.s == c.index and other.wanted and !other.op_in_flight and other.phase != .live) h.unassign(@intCast(k));
                        }
                    } else if (std.ascii.findIgnoreCase(fl.cause, "not cached locally") != null) {
                        rec.phase = .need_get;
                        h.followFailed(op.follow, now_ms);
                    } else h.followFailed(op.follow, now_ms);
                },
                else => {},
            },
        }
        h.pumpS();
    }

    fn gotState(h: *Hub, f: Follow, state: []const u8, now_ms: i64) void {
        const rec = &h.follows.items[f];
        rec.absent = 0;
        const changed = rec.follower.replace(state) catch return;
        rec.last_full = now_ms;
        if (rec.phase == .need_get) rec.phase = .need_subscribe;
        if (rec.hold) return;
        const why = rec.get_why;
        if (why == .catch_up) rec.catch_up = false;
        if (changed or !rec.told) {
            if (changed and why == .full and rec.told) h.full_read_differences += 1;
            rec.told = true;
            h.emit(.{ .changed = .{ .follow = f, .catch_up = why == .catch_up } });
        }
    }

    /// The node doesn't have the contract (yet): asked again later, not counted as a failure.
    fn notThere(h: *Hub, f: Follow, now_ms: i64) void {
        const rec = &h.follows.items[f];
        if (rec.phase != .need_get) return;
        rec.retry_at = now_ms + @min(@as(i64, 30_000), @as(i64, 1_000) << @intCast(@min(rec.absent, 5)));
        rec.absent +|= 1;
    }

    fn followFailed(h: *Hub, f: Follow, now_ms: i64) void {
        const rec = &h.follows.items[f];
        rec.failures +|= 1;
        if (rec.phase != .live and rec.failures >= h.options.follow_lost_after) {
            rec.phase = .lost;
            h.emit(.{ .follow_lost = f });
            return;
        }
        rec.retry_at = now_ms + @min(@as(i64, 30_000), @as(i64, 1_000) << @intCast(@min(rec.failures - 1, 5)));
        if (rec.phase == .live) rec.follower.summary_unsent = rec.follower.summary != null; // send it again
    }

    fn onPush(h: *Hub, c: *Conn, n: client.NotificationView) void {
        const f = h.by_id.get(n.key.id) orelse return;
        const rec = &h.follows.items[f];
        if (!rec.wanted or rec.hold or rec.s != c.index) return;
        switch (rec.follower.apply(n) catch return) {
            .changed => {
                rec.told = true;
                h.emit(.{ .changed = .{ .follow = f, .catch_up = false } });
            },
            .same => {},
            .need_get => rec.get_wanted = true,
        }
    }

    /// An S whose state can't be trusted (an error naming nothing): closed, its follows
    /// subscribed again on the new connection.
    fn restartS(h: *Hub, c: *Conn, why: Why) void {
        h.closeConn(c, why, true);
    }

    // ---- connections ----

    fn wantConnect(h: *Hub, c: *Conn) void {
        if (c.up or c.stopped or h.grant_refused != null) return;
        if (h.now() < c.next_try) return;
        h.connect(c);
    }

    fn connect(h: *Hub, c: *Conn) void {
        const now_ms = h.now();
        const cl = h.gpa.create(client.Client) catch return h.retryLater(c, now_ms);
        cl.* = client.Client.connectWith(h.gpa, h.io, h.options.host, h.options.port, .{
            .timeout = .fromMilliseconds(h.options.connect_timeout_ms),
            .auth_token = h.options.auth_token,
        }) catch {
            h.gpa.destroy(cl);
            return h.retryLater(c, now_ms);
        };
        cl.beginSplit();
        c.gen +%= 1;
        c.cl = cl;
        c.frames = 0;
        c.heard = now_ms;
        c.reader = h.io.concurrent(readLoop, .{ h, c, cl, c.gen }) catch {
            cl.close();
            h.gpa.destroy(cl);
            c.cl = null;
            return h.retryLater(c, now_ms);
        };
        c.up = true;
        c.tries = 0;
        h.emit(.{ .connection = .{ .role = c.role, .index = c.index, .up = true, .why = null } });
        switch (c.role) {
            .d => {
                // the delegates first (but one whose own registration waits), then what waited
                var front: usize = 0;
                for (h.delegates.items, 0..) |reg, i| {
                    const key = types.delegateKey(reg.wasm, reg.parameters);
                    const waiting = for (h.d_queue.items) |q| {
                        if (q.op == .register and std.mem.eql(u8, &q.op.register.key.key, &key.key)) break true;
                    } else false;
                    if (waiting) continue;
                    h.queueRegistration(i, front) catch {};
                    front += 1;
                }
                h.pumpD();
            },
            .p => h.pumpP(),
            .s => h.pumpS(),
        }
    }

    fn retryLater(h: *Hub, c: *Conn, now_ms: i64) void {
        c.tries += 1;
        const down_for = now_ms - c.down_since;
        const pause: i64 = if (down_for < h.options.reconnect_fast_for_ms)
            h.options.reconnect_fast_ms
        else
            @min(@as(i64, h.options.reconnect_max_ms), @as(i64, h.options.reconnect_fast_ms) << @intCast(@min(c.tries, 20)));
        c.next_try = now_ms + pause;
    }

    /// Stops the connection's reader and closes it: shut the socket down (which wakes the
    /// reader's blocked read, on Linux and Windows too), join the reader, then close. Its
    /// requests in flight fail (D, P) or go back to their follows (S). With `reconnect`, a new
    /// one is made at once.
    fn closeConn(h: *Hub, c: *Conn, why: Why, reconnect: bool) void {
        const was_up = c.up;
        if (c.cl) |cl| {
            cl.shutdown();
            if (builtin.is_test) h.close_log.append(h.gpa, 's') catch {};
            if (c.reader) |*r| r.await(h.io);
            if (builtin.is_test) h.close_log.append(h.gpa, 'j') catch {};
            cl.close();
            if (builtin.is_test) h.close_log.append(h.gpa, 'c') catch {};
            h.gpa.destroy(cl);
        }
        c.cl = null;
        c.reader = null;
        c.gen +%= 1;
        c.up = false;
        const now_ms = h.now();
        c.down_since = now_ms;
        c.next_try = if (reconnect) now_ms else std.math.maxInt(i64);
        switch (c.role) {
            .d => if (h.d_flight) |req| {
                h.d_flight = null;
                const kind: Failure.Kind = switch (why) {
                    .timeout, .slot_end => .timeout,
                    .grant_invalid => .grant_invalid,
                    .grant_not_usable => .grant_not_usable,
                    else => .connection,
                };
                if (req.internal) req.op.deinit(h.gpa) else h.finishD(req, .{ .failure = h.failure(kind, switch (kind) {
                    .timeout => "no answer in time: the connection was closed and opened again",
                    .grant_invalid, .grant_not_usable => "the node refused the app grant",
                    else => "the connection to the node was lost with the request in flight: it is not sent again",
                }, kind != .grant_invalid and kind != .grant_not_usable) });
            },
            .p => {
                h.failAllProbes("the connection to the node was lost with the request in flight");
                c.orphans.clearRetainingCapacity();
            },
            .s => {
                c.ops.clearRetainingCapacity();
                c.orphans.clearRetainingCapacity();
                c.full = false;
                c.unwanted = 0;
                c.assigned = 0;
                for (h.follows.items) |*rec| {
                    if (rec.s != c.index) continue;
                    rec.op_in_flight = false;
                    if (!rec.wanted) { // the node frees its subscription with the connection
                        rec.s = null;
                        continue;
                    }
                    c.assigned += 1;
                    if (rec.phase == .live or rec.phase == .need_subscribe) {
                        rec.phase = if (rec.follower.state != null or rec.hold) .need_subscribe else .need_get;
                        rec.catch_up = rec.follower.state != null;
                        rec.follower.summary_unsent = false;
                        rec.retry_at = 0;
                    }
                }
            },
        }
        if (was_up or why == .grant_invalid or why == .grant_not_usable)
            h.emit(.{ .connection = .{ .role = c.role, .index = c.index, .up = false, .why = why } });
    }

    fn readLoop(h: *Hub, c: *Conn, cl: *client.Client, gen: u32) void {
        while (true) {
            const msg = cl.receiveMessage(h.gpa) catch |err| {
                h.push(.{ .conn = c, .gen = gen, .what = .{ .closed = .{ .err = err, .code = cl.close_code } } });
                return;
            };
            h.push(.{ .conn = c, .gen = gen, .what = .{ .msg = msg } });
        }
    }

    /// From any thread: the app's `next`, waiting or the next one called, returns null at once
    /// (another source of the app's work, such as a command on a socket, has something). Events
    /// stay queued for the following `next`.
    pub fn interrupt(h: *Hub) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        h.interrupted = true;
        h.cond.signal(h.io);
    }

    fn takeInterrupt(h: *Hub) bool {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const was = h.interrupted;
        h.interrupted = false;
        return was;
    }

    fn push(h: *Hub, r: Raw) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        h.raw.append(h.gpa, r) catch {
            if (r.what == .msg) h.gpa.free(r.what.msg);
            return;
        };
        h.cond.signal(h.io);
    }

    fn drainRaw(h: *Hub) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.raw.items) |r| if (r.what == .msg) h.gpa.free(r.what.msg);
        h.raw.clearRetainingCapacity();
    }

    // ---- the loop ----

    /// Runs the Hub until it has an event or `deadline` (monotonic ms, `now`) passes (null:
    /// waits for an event), or another thread calls `interrupt` (null). Free each event with
    /// `deinit(gpa)`.
    pub fn next(h: *Hub, deadline: ?i64) ?Event {
        while (true) {
            h.service();
            if (h.takeInterrupt()) return null;
            if (h.events_head < h.events.items.len) {
                const e = h.events.items[h.events_head];
                h.events_head += 1;
                if (h.events_head == h.events.items.len) {
                    h.events.clearRetainingCapacity();
                    h.events_head = 0;
                }
                return e;
            }
            const now_ms = h.now();
            if (deadline) |d| if (now_ms >= d) return null;
            var wake = h.nextTimer(now_ms);
            if (deadline) |d| wake = @min(wake, d);
            h.wait(wake - now_ms);
        }
    }

    fn wait(h: *Hub, ms: i64) void {
        if (ms <= 0) return;
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.raw.items.len > 0 or h.interrupted) return;
        h.cond.waitTimeout(h.io, &h.mutex, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch {};
    }

    /// When the Hub must look again at the latest (it wakes earlier on anything read).
    fn nextTimer(h: *Hub, now_ms: i64) i64 {
        var t = now_ms + 1_000; // liveness, reconnects, follow retries: checked each second
        if (h.d_flight) |r| t = @min(t, r.sent_at.? + r.timeout_ms);
        if (h.d_drop_at) |d| t = @min(t, d);
        for (h.p.probes.items) |q| t = @min(t, q.sent_at + q.timeout_ms);
        for (h.s.items) |c| for (c.ops.items) |op| {
            t = @min(t, op.deadline);
        };
        for (h.d_queue.items) |r| if (!r.internal) {
            t = @min(t, r.queued_at + r.timeout_ms);
        };
        for (h.p_queue.items) |q| t = @min(t, q.queued_at + q.timeout_ms);
        for (h.follows.items) |*rec| if (rec.wanted and rec.phase == .live) switch (rec.follower.subscribeDue(now_ms)) {
            .at => |a| t = @min(t, a),
            else => {},
        };
        return @max(t, now_ms + 1);
    }

    fn service(h: *Hub) void {
        // what the readers read
        h.mutex.lockUncancelable(h.io);
        var batch = h.raw;
        h.raw = .empty;
        h.mutex.unlock(h.io);
        defer batch.deinit(h.gpa);
        for (batch.items) |r| {
            defer if (r.what == .msg) h.gpa.free(r.what.msg);
            if (r.gen != r.conn.gen or !r.conn.up) continue;
            switch (r.what) {
                // the node's word before a grant close: the close code decides (round 2 m4)
                .msg => |m| if (!client.isAuthRefusal(m)) switch (r.conn.role) {
                    .d => h.onD(m),
                    .p => h.onP(m),
                    .s => h.onS(r.conn, m),
                },
                .closed => |cl| h.onClosed(r.conn, cl.code),
            }
        }
        const now_ms = h.now();
        h.timers(now_ms);
        if (now_ms - h.last_liveness >= 1_000) {
            h.last_liveness = now_ms;
            h.liveness(now_ms);
        }
        h.pumpD();
        h.pumpP();
        h.pumpS();
        if (h.options.recycle) |recycle| for (h.s.items, 0..) |c, i| if (h.recycleDue(c)) recycle(h, @intCast(i));
    }

    fn onClosed(h: *Hub, c: *Conn, code: ?u16) void {
        switch (code orelse 0) {
            4401 => h.grantRefused(.grant_invalid),
            4403 => h.grantRefused(.grant_not_usable),
            4503 => h.closeConn(c, .grant_unavailable, true),
            else => h.closeConn(c, .closed, true),
        }
    }

    /// One token for every connection: a refused grant stops them all, and every request
    /// waiting fails.
    fn grantRefused(h: *Hub, kind: Failure.Kind) void {
        h.grant_refused = kind;
        const why: Why = if (kind == .grant_invalid) .grant_invalid else .grant_not_usable;
        for ([_]*Conn{ h.d, h.p }) |c| {
            c.stopped = true;
            h.closeConn(c, why, false);
        }
        for (h.s.items) |c| {
            c.stopped = true;
            h.closeConn(c, why, false);
        }
        for (h.d_queue.items) |req| {
            if (req.internal) req.op.deinit(h.gpa) else h.finishD(req, .{ .failure = h.failure(kind, "the node refused the app grant", false) });
        }
        h.d_queue.clearRetainingCapacity();
        for (h.p_queue.items) |q| h.emit(.{ .answer = .{ .ticket = q.ticket, .result = .{ .failure = h.failure(kind, "the node refused the app grant", false) } } });
        h.p_queue.clearRetainingCapacity();
    }

    fn timers(h: *Hub, now_ms: i64) void {
        // D: the request in flight, then the ones waiting for a D
        if (h.d_flight) |req| if (now_ms >= req.sent_at.? + req.timeout_ms) h.closeConn(h.d, .timeout, true);
        if (h.d_drop_at) |at| if (now_ms >= at) {
            h.d_drop_at = null;
            if (h.d_flight) |req| if (!req.op.isDelegate()) h.closeConn(h.d, .slot_end, true);
        };
        var i: usize = 0;
        while (i < h.d_queue.items.len) {
            const req = h.d_queue.items[i];
            if (!req.internal and now_ms >= req.queued_at + req.timeout_ms) {
                _ = h.d_queue.orderedRemove(i);
                h.finishD(req, .{ .failure = h.failure(.timeout, "no connection to the node in time", true) });
            } else i += 1;
        }
        // P: a timed-out probe answers and leaves an orphan; a waiting one times out too
        i = 0;
        while (i < h.p.probes.items.len) {
            const q = h.p.probes.items[i];
            if (now_ms >= q.sent_at + q.timeout_ms) {
                _ = h.p.probes.orderedRemove(i);
                h.p.orphans.append(h.gpa, .{ .id = q.id, .until = now_ms + h.options.orphan_ms }) catch {};
                h.emit(.{ .answer = .{ .ticket = q.ticket, .result = .{ .failure = h.failure(.timeout, "no answer in time", true) } } });
            } else i += 1;
        }
        i = 0;
        while (i < h.p_queue.items.len) {
            const q = h.p_queue.items[i];
            if (now_ms >= q.queued_at + q.timeout_ms) {
                _ = h.p_queue.orderedRemove(i);
                h.emit(.{ .answer = .{ .ticket = q.ticket, .result = .{ .failure = h.failure(.timeout, "no connection to the node in time", true) } } });
            } else i += 1;
        }
        expire(&h.p.orphans, now_ms);
        // S: a timed-out op leaves an orphan and counts against its follow; the S stays
        for (h.s.items) |c| {
            i = 0;
            while (i < c.ops.items.len) {
                const op = c.ops.items[i];
                if (now_ms >= op.deadline) {
                    _ = c.ops.orderedRemove(i);
                    c.orphans.append(h.gpa, .{ .id = op.id, .until = now_ms + h.options.orphan_ms }) catch {};
                    const rec = &h.follows.items[op.follow];
                    rec.op_in_flight = false;
                    if (rec.wanted) h.followFailed(op.follow, now_ms);
                } else i += 1;
            }
            expire(&c.orphans, now_ms);
        }
    }

    fn expire(list: *std.ArrayList(Orphan), now_ms: i64) void {
        var i: usize = 0;
        while (i < list.items.len) {
            if (now_ms >= list.items[i].until) _ = list.orderedRemove(i) else i += 1;
        }
    }

    /// A connection the node sent nothing on (not even a ping) for `silence_ms` is closed.
    fn liveness(h: *Hub, now_ms: i64) void {
        for ([_]*Conn{ h.d, h.p }) |c| h.checkHeard(c, now_ms);
        for (h.s.items) |c| h.checkHeard(c, now_ms);
    }

    fn checkHeard(h: *Hub, c: *Conn, now_ms: i64) void {
        const cl = c.cl orelse return;
        if (!c.up) return;
        const frames = cl.frames_read.load(.monotonic);
        if (frames != c.frames) {
            c.frames = frames;
            c.heard = now_ms;
        } else if (now_ms - c.heard >= h.options.silence_ms) h.closeConn(c, .silent, true);
    }

    fn recycleDue(h: *Hub, c: *Conn) bool {
        if (!c.up or c.unwanted * 2 <= c.assigned) return false;
        const end = h.window_end orelse return true;
        const now_ms = h.now();
        if (now_ms < end - 60_000 or now_ms > end) return true;
        for (h.follows.items) |rec| if (rec.wanted and rec.wakes and rec.s == c.index) return false;
        return true;
    }

    // ---- events and failures ----

    fn emit(h: *Hub, e: Event) void {
        h.events.append(h.gpa, e) catch e.deinit(h.gpa);
    }

    fn fail(h: *Hub, t: Ticket, kind: Failure.Kind, text: []const u8, transient: bool, retry: ?u64) !void {
        var f = h.failure(kind, text, transient);
        f.retry_after_ms = retry;
        h.emit(.{ .answer = .{ .ticket = t, .result = .{ .failure = f } } });
    }

    fn failure(h: *Hub, kind: Failure.Kind, text: []const u8, transient: bool) Failure {
        const a = h.gpa.dupe(u8, text) catch @constCast(@as([]const u8, ""));
        const b = h.gpa.dupe(u8, text) catch @constCast(@as([]const u8, ""));
        return .{ .kind = kind, .node_text = a, .cause = b, .transient = transient };
    }

    /// The node's failure: its whole text, and the delegate's own words apart (a delegate's
    /// `d.fail` reaches a client as an `OperationError` "execution error, cause <text>", or a
    /// `DelegateExecutionError`).
    fn nodeFailure(h: *Hub, f: client.Failure) Failure {
        var buf: [1024]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        f.format(&w) catch {};
        const retry = f.retryAfterMs();
        const transient = f.isTransient() or retry != null;
        var out = h.failure(if (retry != null) .rate_limited else .node, w.buffered(), transient);
        out.retry_after_ms = retry;
        const inner = causeOf(f.cause);
        if (inner.len != out.cause.len) {
            h.gpa.free(out.cause);
            out.cause = h.gpa.dupe(u8, inner) catch @constCast(@as([]const u8, ""));
        }
        return out;
    }
};

/// The delegate's or contract's own text inside the node's wrapping.
pub fn causeOf(cause: []const u8) []const u8 {
    const marker = "execution error, cause ";
    if (std.mem.indexOf(u8, cause, marker)) |at| return cause[at + marker.len ..];
    return cause;
}

fn deadlineIn(io: Io, ms: u32) Io.Timeout {
    return (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
}

test {
    _ = @import("hub_test.zig");
}
