//! The Follower: a native program's copy of one contract's state, kept in step with the node
//! by deltas (as freenet.js's `follow`), with no sockets of its own: the Hub (`hub.zig`) gets,
//! subscribes and delivers the pushes; this file decides what the copy becomes and what the
//! Hub must ask for next.
//!
//! The node sends a subscribed client deltas only against the summary it registered with, so
//! the copy is merged with the contract's own code (`Merger`, linked per code hash: an app passes
//! its contract modules through `freenet.contract.native`), summarized, and subscribed again
//! with that summary, once per burst and no sooner than `resubscribe_ms` after the last.
//! A delta may repeat what the copy has (the node computes it against a summary that may be
//! older than the copy: seen on freenet 0.2.173), so a merge that changes nothing is `.same`,
//! not a change. A merge that fails, an update about a related contract, or a delta with no
//! copy to merge into asks for a get (`.need_get`). A code hash with no linked merger (an
//! older rules version's contract) is followed by Subscribe without a summary and a get on
//! every delta.
//!
//! Not thread-safe: the Hub calls it on the app's thread only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const client = @import("client.zig");
const contract = @import("contract.zig");
const types = @import("types.zig");

/// A contract's merge and summary, called natively: `of(Impl)` for a contract module
/// (through `contract.native.Native(Impl)`), or functions of the app's own.
pub const Merger = struct {
    ctx: ?*anyopaque = null,
    /// The state after `update` is merged into `state` (owned, allocated with `gpa`).
    merge_fn: *const fn (ctx: ?*anyopaque, gpa: Allocator, parameters: []const u8, state: []const u8, update: contract.Update) Error![]u8,
    /// The state's summary (owned, allocated with `gpa`).
    summarize_fn: *const fn (ctx: ?*anyopaque, gpa: Allocator, parameters: []const u8, state: []const u8) Error![]u8,

    /// The contract refused the merge or the summary (its error is the node's to report).
    pub const Error = error{ MergeFailed, OutOfMemory };

    /// A contract module's own `updateState` and `summarizeState`, run natively.
    pub fn of(comptime Impl: type) Merger {
        const N = contract.native.Native(Impl);
        const S = struct {
            fn merge(_: ?*anyopaque, gpa: Allocator, parameters: []const u8, state: []const u8, update: contract.Update) Error![]u8 {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                return switch (try N.update(arena.allocator(), parameters, state, &.{update})) {
                    .ok => |r| switch (r) {
                        .new_state => |s| try gpa.dupe(u8, s),
                        .requires => error.MergeFailed, // a related contract: the node's own state is the answer
                    },
                    .err => error.MergeFailed,
                };
            }
            fn summarize(_: ?*anyopaque, gpa: Allocator, parameters: []const u8, state: []const u8) Error![]u8 {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                return switch (try N.summarize(arena.allocator(), parameters, state)) {
                    .ok => |s| try gpa.dupe(u8, s),
                    .err => error.MergeFailed,
                };
            }
        };
        return .{ .merge_fn = S.merge, .summarize_fn = S.summarize };
    }

    pub fn merge(m: Merger, gpa: Allocator, parameters: []const u8, state: []const u8, update: contract.Update) Error![]u8 {
        return m.merge_fn(m.ctx, gpa, parameters, state, update);
    }

    pub fn summarize(m: Merger, gpa: Allocator, parameters: []const u8, state: []const u8) Error![]u8 {
        return m.summarize_fn(m.ctx, gpa, parameters, state);
    }
};

/// A contract named the way the node names it: its code hash and its parameters' bytes.
pub const Contract = struct {
    code_hash: types.CodeHash,
    parameters: []const u8,

    /// BLAKE3(code hash ‖ parameters), the contract instance id.
    pub fn id(c: Contract) types.ContractInstanceId {
        return types.blake3(&.{ &c.code_hash, c.parameters });
    }
};

/// What a push did to the copy.
pub const Applied = enum {
    /// The copy changed.
    changed,
    /// The update was already in the copy (a repeated delta): nothing to tell.
    same,
    /// The copy can't be brought forward from the push: get the state.
    need_get,
};

pub const Follower = struct {
    gpa: Allocator,
    id: types.ContractInstanceId,
    code_hash: types.CodeHash,
    parameters: []u8,
    merger: ?Merger,
    /// The shortest time between two Subscribes with a new summary.
    resubscribe_ms: u32,
    /// The copy (owned), null until the first state.
    state: ?[]u8 = null,
    /// The summary of `state` (owned), what a Subscribe sends. Null without a merger (or a copy):
    /// then the node pushes whole states.
    summary: ?[]u8 = null,
    /// A newer summary than the one the node has: a Subscribe is due (`subscribeDue`).
    summary_unsent: bool = false,
    /// When the last summary went (monotonic ms).
    sent_at: i64 = std.math.minInt(i64) / 2,

    pub fn init(gpa: Allocator, c: Contract, merger: ?Merger, resubscribe_ms: u32) Allocator.Error!Follower {
        return .{
            .gpa = gpa,
            .id = c.id(),
            .code_hash = c.code_hash,
            .parameters = try gpa.dupe(u8, c.parameters),
            .merger = merger,
            .resubscribe_ms = resubscribe_ms,
        };
    }

    pub fn deinit(f: *Follower) void {
        f.gpa.free(f.parameters);
        f.clear();
    }

    /// Drops the copy and its summary (a forgotten follow keeps no memory).
    pub fn clear(f: *Follower) void {
        if (f.state) |s| f.gpa.free(s);
        if (f.summary) |s| f.gpa.free(s);
        f.state = null;
        f.summary = null;
        f.summary_unsent = false;
    }

    /// The copy, lent: valid until the follower next changes.
    pub fn copy(f: *const Follower) ?[]const u8 {
        return f.state;
    }

    /// A whole state (a get's answer, a pushed `State`, the hourly read) replaces the copy,
    /// whatever it held. Returns whether the copy changed.
    pub fn replace(f: *Follower, state: []const u8) Allocator.Error!bool {
        if (f.state) |old| if (std.mem.eql(u8, old, state)) return false;
        const owned = try f.gpa.dupe(u8, state);
        errdefer f.gpa.free(owned);
        try f.take(owned);
        return true;
    }

    /// A push for this contract (lent: nothing of it is kept).
    pub fn apply(f: *Follower, push: client.NotificationView) Allocator.Error!Applied {
        switch (push.kind) {
            .state, .state_and_delta => return if (try f.replace(push.state)) .changed else .same,
            .related_state, .related_delta, .related_state_and_delta => return .need_get,
            .delta => {
                const m = f.merger orelse return .need_get;
                const old = f.state orelse return .need_get;
                const merged = m.merge(f.gpa, f.parameters, old, .{ .delta = push.delta }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.MergeFailed => return .need_get,
                };
                if (std.mem.eql(u8, merged, old)) {
                    f.gpa.free(merged);
                    return .same;
                }
                try f.take(merged);
                return .changed;
            },
        }
    }

    /// Takes `owned` as the copy and summarizes it (a summary that fails leaves none: the next
    /// Subscribe asks for whole states).
    fn take(f: *Follower, owned: []u8) Allocator.Error!void {
        if (f.state) |s| f.gpa.free(s);
        f.state = owned;
        if (f.summary) |s| f.gpa.free(s);
        f.summary = null;
        if (f.merger) |m| {
            f.summary = m.summarize(f.gpa, f.parameters, owned) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.MergeFailed => null,
            };
            f.summary_unsent = f.summary != null;
        }
    }

    /// Whether a Subscribe with the newer summary is due at `now` (monotonic ms): after a
    /// change, once per burst, no sooner than `resubscribe_ms` after the last. Returns the
    /// time it will be due if it's waiting, else null.
    pub fn subscribeDue(f: *const Follower, now: i64) SubscribeDue {
        if (!f.summary_unsent) return .none;
        const at = f.sent_at + f.resubscribe_ms;
        return if (now >= at) .now else .{ .at = at };
    }

    /// The Hub sent a Subscribe with `summary` at `now`.
    pub fn sent(f: *Follower, now: i64) void {
        f.sent_at = now;
        f.summary_unsent = false;
    }
};

pub const SubscribeDue = union(enum) { none, now, at: i64 };

// ---- tests ----

const testing = std.testing;

/// Lines, sorted, no duplicates; merge is the union; the summary is the line count and the
/// lines joined; a delta line "bad" makes the merge fail.
pub const TestLines = struct {
    pub fn validateState(_: *contract.Contract, _: []const u8, _: contract.RelatedContracts) !contract.ValidateResult {
        return .valid;
    }
    pub fn updateState(c: *contract.Contract, state: []const u8, updates: *contract.Updates) !contract.UpdateResult {
        var set: std.ArrayList([]const u8) = .empty;
        try addLines(c.allocator, &set, state);
        while (try updates.next()) |u| switch (u) {
            .delta => |d| {
                if (std.mem.indexOf(u8, d, "bad") != null) return c.fail("a bad line");
                try addLines(c.allocator, &set, d);
            },
            .state => |s| try addLines(c.allocator, &set, s),
            else => return error.InvalidUpdate,
        };
        return .{ .new_state = try joinLines(c.allocator, &set) };
    }
    pub fn summarizeState(c: *contract.Contract, state: []const u8) ![]const u8 {
        return std.fmt.allocPrint(c.allocator, "{d}", .{std.mem.count(u8, state, "\n")});
    }
    pub fn getStateDelta(c: *contract.Contract, state: []const u8, _: []const u8) ![]const u8 {
        return c.allocator.dupe(u8, state);
    }

    pub fn addLines(gpa: Allocator, set: *std.ArrayList([]const u8), text: []const u8) !void {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| if (l.len > 0) try set.append(gpa, l);
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    pub fn joinLines(gpa: Allocator, set: *std.ArrayList([]const u8)) ![]const u8 {
        std.mem.sort([]const u8, set.items, {}, lessThan);
        var out: std.ArrayList(u8) = .empty;
        var prev: ?[]const u8 = null;
        for (set.items) |l| {
            if (prev) |p| if (std.mem.eql(u8, p, l)) continue;
            try out.appendSlice(gpa, l);
            try out.append(gpa, '\n');
            prev = l;
        }
        return out.items;
    }
};

fn pushOf(kind: std.meta.Tag(client.Notification.Update), state: []const u8, delta: []const u8) client.NotificationView {
    return .{ .key = .{ .id = @splat(0), .code_hash = @splat(1) }, .kind = kind, .state = state, .delta = delta };
}

fn testFollower(merger: ?Merger) !Follower {
    return Follower.init(testing.allocator, .{ .code_hash = @splat(1), .parameters = "p" }, merger, 0);
}

test "follower: a delta merges by the contract's code; a repeated delta is no change" {
    var f = try testFollower(.of(TestLines));
    defer f.deinit();
    try testing.expect(try f.replace("a\n"));
    try testing.expectEqualStrings("1", f.summary.?);
    try testing.expectEqual(Applied.changed, try f.apply(pushOf(.delta, "", "b\n")));
    try testing.expectEqualStrings("a\nb\n", f.copy().?);
    try testing.expectEqualStrings("2", f.summary.?);
    // the node computes a push against an older summary: lines the copy has come again
    try testing.expectEqual(Applied.same, try f.apply(pushOf(.delta, "", "b\n")));
    try testing.expectEqual(Applied.changed, try f.apply(pushOf(.delta, "", "b\nc\n")));
    try testing.expectEqualStrings("a\nb\nc\n", f.copy().?);
    try testing.expectEqual(Applied.same, try f.apply(pushOf(.delta, "", "a\nb\nc\n")));
}

test "follower: whole states replace; a failed merge, a related update or no copy asks for a get" {
    var f = try testFollower(.of(TestLines));
    defer f.deinit();
    try testing.expectEqual(Applied.need_get, try f.apply(pushOf(.delta, "", "x\n"))); // no copy yet
    try testing.expectEqual(Applied.changed, try f.apply(pushOf(.state, "z\n", "")));
    try testing.expectEqual(Applied.same, try f.apply(pushOf(.state, "z\n", "")));
    try testing.expectEqual(Applied.need_get, try f.apply(pushOf(.delta, "", "bad\n")));
    try testing.expectEqualStrings("z\n", f.copy().?); // unchanged by the failed merge
    try testing.expectEqual(Applied.need_get, try f.apply(pushOf(.related_delta, "", "y\n")));
    try testing.expectEqual(Applied.changed, try f.apply(pushOf(.state_and_delta, "q\n", "q\n")));
    try testing.expect(!try f.replace("q\n"));
    try testing.expect(try f.replace("r\n")); // the hourly read replaces whatever the copy held
    try testing.expectEqualStrings("r\n", f.copy().?);
}

test "follower: no merger (an older code hash): no summary, a get on every delta" {
    var f = try testFollower(null);
    defer f.deinit();
    try testing.expect(try f.replace("a\n"));
    try testing.expect(f.summary == null);
    try testing.expectEqual(SubscribeDue.none, f.subscribeDue(0));
    try testing.expectEqual(Applied.need_get, try f.apply(pushOf(.delta, "", "b\n")));
    try testing.expectEqual(Applied.changed, try f.apply(pushOf(.state, "a\nb\n", "")));
}

test "follower: one Subscribe per burst, no sooner than resubscribe_ms after the last" {
    var f = try Follower.init(testing.allocator, .{ .code_hash = @splat(1), .parameters = "p" }, .of(TestLines), 1000);
    defer f.deinit();
    _ = try f.replace("a\n");
    try testing.expectEqual(SubscribeDue.now, f.subscribeDue(5000));
    f.sent(5000);
    try testing.expectEqual(SubscribeDue.none, f.subscribeDue(5001));
    _ = try f.apply(pushOf(.delta, "", "b\n"));
    _ = try f.apply(pushOf(.delta, "", "c\n")); // the burst: one Subscribe with the latest summary
    try testing.expectEqual(SubscribeDue{ .at = 6000 }, f.subscribeDue(5500));
    try testing.expectEqual(SubscribeDue.now, f.subscribeDue(6000));
    try testing.expectEqualStrings("3", f.summary.?);
}

test "contract id: BLAKE3(code hash ‖ parameters), as types.contractInstanceId" {
    const wasm = "\x00asm-not-really";
    const c: Contract = .{ .code_hash = types.codeHash(wasm), .parameters = "params" };
    try testing.expectEqualSlices(u8, &types.contractInstanceId(wasm, "params"), &c.id());
}
