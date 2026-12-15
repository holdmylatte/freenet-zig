//! The Hub against FakeNode: a node on loopback sockets, run on threads of its own, that
//! speaks the node's WebSocket API (bincode over binary frames) with scripted behaviour:
//! delays, unanswered requests, the per-connection subscription cap, pushes, keyless errors,
//! close codes, silence and restarts.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const hub = @import("hub.zig");
const client = @import("client.zig");
const types = @import("types.zig");
const follow = @import("follow.zig");

const Hub = hub.Hub;

const Contract = struct { code_hash: [32]u8, state: std.ArrayList(u8) };

const FConn = struct {
    node: *FakeNode,
    stream: Io.net.Stream,
    write_mutex: Io.Mutex = .init,
    /// Requests read and not yet answered (the answerer takes them in order).
    queue: std.ArrayList([]u8) = .empty,
    queue_mutex: Io.Mutex = .init,
    queue_cond: Io.Condition = .init,
    closed: std.atomic.Value(bool) = .init(false),
    subs: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    reader: ?Io.Future(void) = null,
    answerer: ?Io.Future(void) = null,
    is_delegate_conn: bool = false,
    /// What this connection was sent, in order: 'R' register, 'M' message, 'G' get, 'S'
    /// subscribe, 'U' update, 'P' put.
    log: std.ArrayList(u8) = .empty,
};

const FakeNode = struct {
    gpa: Allocator,
    io: Io,
    server: Io.net.Server,
    acceptor: ?Io.Future(void) = null,
    mutex: Io.Mutex = .init,
    conns: std.ArrayList(*FConn) = .empty,
    contracts: std.AutoHashMapUnmanaged([32]u8, Contract) = .empty,

    // behaviour
    cap: u32 = 500,
    message_delay_ms: u32 = 0,
    get_delay_ms: u32 = 0,
    subscribe_delay_ms: u32 = 0,
    /// Gets of these contracts are never answered.
    silent_gets: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    /// Subscribes to these are refused with a keyed error.
    refused_subscribes: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    /// Subscribes to these are never answered.
    silent_subscribes: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    /// The next Subscribe to each of these is refused as "not cached locally" (once).
    not_cached_once: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    subscribes_seen: u32 = 0,
    /// The next Subscribe is answered with an error naming nothing.
    keyless_next_subscribe: bool = false,
    /// The next delegate message is answered with the node's backoff refusal.
    rate_limit_next_message: bool = false,
    /// A delegate message whose payload starts "fail" is answered with an OperationError.
    /// New connections are refused after the upgrade with this close code.
    close_with: ?u16 = null,
    /// New connections are closed at once (the node is down).
    down: bool = false,
    pings_every_ms: u32 = 0,
    /// Each new connection first sends one message of this many bytes, reading nothing until
    /// it has gone (a node that writes while the client writes).
    hello_bytes: usize = 0,

    // counts
    max_outstanding: usize = 0,
    messages_seen: std.ArrayList([]u8) = .empty,
    accepted: u32 = 0,

    fn start(gpa: Allocator, io: Io) !*FakeNode {
        const n = try gpa.create(FakeNode);
        var addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        n.* = .{ .gpa = gpa, .io = io, .server = try addr.listen(io, .{}) };
        n.acceptor = try io.concurrent(acceptLoop, .{n});
        return n;
    }

    fn port(n: *FakeNode) u16 {
        return n.server.socket.address.getPort();
    }

    fn stop(n: *FakeNode) void {
        if (n.acceptor) |*a| _ = a.cancel(n.io);
        n.dropAll();
        n.server.deinit(n.io);
        var it = n.contracts.valueIterator();
        while (it.next()) |c| c.state.deinit(n.gpa);
        n.contracts.deinit(n.gpa);
        n.silent_gets.deinit(n.gpa);
        n.refused_subscribes.deinit(n.gpa);
        n.silent_subscribes.deinit(n.gpa);
        n.not_cached_once.deinit(n.gpa);
        for (n.messages_seen.items) |m| n.gpa.free(m);
        n.messages_seen.deinit(n.gpa);
        n.conns.deinit(n.gpa);
        n.gpa.destroy(n);
    }

    /// Closes every connection (a node restart, as clients see it).
    fn dropAll(n: *FakeNode) void {
        n.mutex.lockUncancelable(n.io);
        const conns = n.conns.toOwnedSlice(n.gpa) catch unreachable;
        n.mutex.unlock(n.io);
        defer n.gpa.free(conns);
        for (conns) |c| n.closeConn(c);
    }

    fn closeConn(n: *FakeNode, c: *FConn) void {
        c.closed.store(true, .release);
        c.stream.shutdown(n.io, .both) catch {};
        c.queue_mutex.lockUncancelable(n.io);
        c.queue_cond.broadcast(n.io);
        c.queue_mutex.unlock(n.io);
        if (c.reader) |*r| r.await(n.io);
        if (c.answerer) |*a| a.await(n.io);
        c.stream.close(n.io);
        for (c.queue.items) |m| n.gpa.free(m);
        c.queue.deinit(n.gpa);
        c.subs.deinit(n.gpa);
        c.log.deinit(n.gpa);
        n.gpa.destroy(c);
    }

    fn connCount(n: *FakeNode) usize {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        return n.conns.items.len;
    }

    /// Puts a contract's state (lines) as the node holds it.
    fn add(n: *FakeNode, id: [32]u8, code_hash: [32]u8, state: []const u8) !void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const gop = try n.contracts.getOrPut(n.gpa, id);
        if (!gop.found_existing) gop.value_ptr.* = .{ .code_hash = code_hash, .state = .empty };
        gop.value_ptr.state.clearRetainingCapacity();
        try gop.value_ptr.state.appendSlice(n.gpa, state);
    }

    /// Merges `lines` into the contract and pushes them, as a delta, to every subscriber;
    /// `times` pushes the same delta that many times (as a node does against an older summary).
    fn change(n: *FakeNode, id: [32]u8, lines: []const u8, times: usize) !void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const c = n.contracts.getPtr(id) orelse return error.NoSuchContract;
        var arena: std.heap.ArenaAllocator = .init(n.gpa);
        defer arena.deinit();
        var set: std.ArrayList([]const u8) = .empty;
        try follow.TestLines.addLines(arena.allocator(), &set, c.state.items);
        try follow.TestLines.addLines(arena.allocator(), &set, lines);
        const merged = try follow.TestLines.joinLines(arena.allocator(), &set);
        c.state.clearRetainingCapacity();
        try c.state.appendSlice(n.gpa, merged);
        for (n.conns.items) |fc| if (fc.subs.contains(id)) {
            for (0..times) |_| {
                var msg: std.ArrayList(u8) = .empty;
                defer msg.deinit(n.gpa);
                try msg.appendSlice(n.gpa, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0 });
                try msg.appendSlice(n.gpa, &id);
                try msg.appendSlice(n.gpa, &c.code_hash);
                try msg.appendSlice(n.gpa, &[_]u8{ 1, 0, 0, 0 });
                try appendBytes(n.gpa, &msg, lines);
                send(n.io, fc, msg.items);
            }
        };
    }

    fn acceptLoop(n: *FakeNode) void {
        while (true) {
            const s = n.server.accept(n.io) catch return;
            n.accepted += 1;
            if (n.down) {
                s.close(n.io);
                continue;
            }
            const c = n.gpa.create(FConn) catch return;
            c.* = .{ .node = n, .stream = s };
            if (!handshake(n.io, s)) {
                s.close(n.io);
                n.gpa.destroy(c);
                continue;
            }
            if (n.close_with) |code| {
                // the node's word, then its close: Err(Unhandled { "AUTH_TOKEN_INVALID: …" })
                var msg: std.ArrayList(u8) = .empty;
                defer msg.deinit(n.gpa);
                msg.appendSlice(n.gpa, &[_]u8{ 1, 0, 0, 0, 6, 0, 0, 0 }) catch {};
                appendBytes(n.gpa, &msg, "AUTH_TOKEN_INVALID: the grant was revoked") catch {};
                send(n.io, c, msg.items);
                const payload = [_]u8{ @intCast(code >> 8), @intCast(code & 0xff) } ++ "AUTH_TOKEN_INVALID".*;
                sendFrame(n.io, c, 8, &payload);
                s.shutdown(n.io, .both) catch {};
                s.close(n.io);
                n.gpa.destroy(c);
                continue;
            }
            n.mutex.lockUncancelable(n.io);
            n.conns.append(n.gpa, c) catch {};
            n.mutex.unlock(n.io);
            c.reader = n.io.concurrent(readLoop, .{c}) catch null;
            c.answerer = n.io.concurrent(answerLoop, .{c}) catch null;
        }
    }

    fn readLoop(c: *FConn) void {
        const n = c.node;
        if (n.hello_bytes > 0) {
            // Ok(HostResponse::Ok) padded: one big message, written before anything is read
            const big = n.gpa.alloc(u8, n.hello_bytes) catch return;
            defer n.gpa.free(big);
            @memset(big, 0);
            big[4] = 3;
            send(n.io, c, big);
        }
        var rbuf: [64 * 1024]u8 = undefined;
        var r = c.stream.reader(n.io, &rbuf);
        var last_ping = Io.Timestamp.now(n.io, .awake).toMilliseconds();
        while (!c.closed.load(.acquire)) {
            const msg = readClientMessage(n.gpa, &r.interface) catch return;
            const now_ms = Io.Timestamp.now(n.io, .awake).toMilliseconds();
            if (n.pings_every_ms > 0 and now_ms - last_ping >= n.pings_every_ms) {
                sendFrame(n.io, c, 9, "p");
                last_ping = now_ms;
            }
            const m = msg orelse continue; // a control frame
            c.queue_mutex.lockUncancelable(n.io);
            c.queue.append(n.gpa, m) catch n.gpa.free(m);
            n.mutex.lockUncancelable(n.io);
            n.max_outstanding = @max(n.max_outstanding, c.queue.items.len);
            n.mutex.unlock(n.io);
            c.queue_cond.signal(n.io);
            c.queue_mutex.unlock(n.io);
        }
    }

    fn answerLoop(c: *FConn) void {
        const n = c.node;
        while (true) {
            c.queue_mutex.lockUncancelable(n.io);
            while (c.queue.items.len == 0 and !c.closed.load(.acquire)) c.queue_cond.waitUncancelable(n.io, &c.queue_mutex);
            if (c.closed.load(.acquire)) {
                c.queue_mutex.unlock(n.io);
                return;
            }
            const req = c.queue.items[0];
            c.queue_mutex.unlock(n.io);
            n.answer(c, req);
            c.queue_mutex.lockUncancelable(n.io);
            _ = c.queue.orderedRemove(0);
            c.queue_mutex.unlock(n.io);
            n.gpa.free(req);
        }
    }

    fn sleep(n: *FakeNode, ms: u32) void {
        if (ms > 0) n.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    fn answer(n: *FakeNode, c: *FConn, req: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(n.gpa);
        const gpa = n.gpa;
        const op = std.mem.readInt(u32, req[0..4], .little);
        const kind = std.mem.readInt(u32, req[4..8], .little);
        if (op == 0) { // DelegateOp
            c.is_delegate_conn = true;
            if (kind == 1) { // RegisterDelegate
                c.log.append(gpa, 'R') catch {};
                out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 3, 0, 0, 0 }) catch {};
                return send(n.io, c, out.items);
            }
            // ApplicationMessages { key, params, inbound: [ApplicationMessage { payload, .. }] }
            c.log.append(gpa, 'M') catch {};
            const key = req[8..40];
            const code = req[40..72];
            var at: usize = 72;
            const plen = std.mem.readInt(u64, req[at..][0..8], .little);
            at += 8 + plen + 8 + 4;
            const len = std.mem.readInt(u64, req[at..][0..8], .little);
            const payload = req[at + 8 ..][0..len];
            n.mutex.lockUncancelable(n.io);
            n.messages_seen.append(gpa, gpa.dupe(u8, payload) catch unreachable) catch {};
            const limited = n.rate_limit_next_message;
            n.rate_limit_next_message = false;
            n.mutex.unlock(n.io);
            n.sleep(n.message_delay_ms);
            if (std.mem.eql(u8, payload, "never")) return;
            if (limited) {
                // Err(RequestError(DelegateError(ExecutionError("delegate … rate limited …"))))
                out.appendSlice(gpa, &[_]u8{ 1, 0, 0, 0, 8, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 }) catch {};
                appendBytes(gpa, &out, "delegate D1 is rate limited after repeated failures; retry in 101 ms") catch {};
                return send(n.io, c, out.items);
            }
            if (std.mem.startsWith(u8, payload, "fail")) {
                out.appendSlice(gpa, &[_]u8{ 1, 0, 0, 0, 9, 0, 0, 0 }) catch {}; // OperationError { cause }
                appendBytes(gpa, &out, "execution error, cause the request names a record this delegate doesn't hold") catch {};
                return send(n.io, c, out.items);
            }
            out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 1, 0, 0, 0 }) catch {};
            out.appendSlice(gpa, key) catch {};
            out.appendSlice(gpa, code) catch {};
            out.appendSlice(gpa, &[_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }) catch {}; // one ApplicationMessage
            var reply: std.ArrayList(u8) = .empty;
            defer reply.deinit(gpa);
            reply.appendSlice(gpa, "re:") catch {};
            reply.appendSlice(gpa, payload) catch {};
            appendBytes(gpa, &out, reply.items) catch {};
            appendBytes(gpa, &out, "") catch {};
            out.append(gpa, 1) catch {};
            return send(n.io, c, out.items);
        }
        const id: [32]u8 = if (req.len >= 40) req[8..40].* else @splat(0);
        switch (kind) {
            0 => { // Put: answer PutResponse for the contract the parameters name
                c.log.append(gpa, 'P') catch {};
                var at: usize = 16;
                const wlen = std.mem.readInt(u64, req[at..][0..8], .little);
                at += 8 + wlen + 32;
                const plen = std.mem.readInt(u64, req[at..][0..8], .little);
                at += 8 + plen;
                const pid = req[at..][0..32];
                const code = req[at + 32 ..][0..32];
                out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 }) catch {};
                out.appendSlice(gpa, pid) catch {};
                out.appendSlice(gpa, code) catch {};
                return send(n.io, c, out.items);
            },
            1 => { // Update { key, Delta }
                c.log.append(gpa, 'U') catch {};
                const delta_len = std.mem.readInt(u64, req[76..84], .little);
                n.change(id, req[84..][0..delta_len], 1) catch {};
                n.mutex.lockUncancelable(n.io);
                const code = if (n.contracts.get(id)) |k| k.code_hash else @as([32]u8, @splat(0));
                n.mutex.unlock(n.io);
                out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0 }) catch {};
                out.appendSlice(gpa, &id) catch {};
                out.appendSlice(gpa, &code) catch {};
                appendBytes(gpa, &out, "sum") catch {};
                return send(n.io, c, out.items);
            },
            2 => { // Get
                c.log.append(gpa, 'G') catch {};
                n.mutex.lockUncancelable(n.io);
                const silent = n.silent_gets.contains(id);
                n.mutex.unlock(n.io);
                if (silent) return;
                n.sleep(n.get_delay_ms);
                n.mutex.lockUncancelable(n.io);
                if (n.contracts.get(id)) |k| {
                    out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }) catch {};
                    out.appendSlice(gpa, &id) catch {};
                    out.appendSlice(gpa, &k.code_hash) catch {};
                    out.append(gpa, 0) catch {};
                    appendBytes(gpa, &out, k.state.items) catch {};
                } else {
                    out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0 }) catch {};
                    out.appendSlice(gpa, &id) catch {};
                }
                n.mutex.unlock(n.io);
                return send(n.io, c, out.items);
            },
            3 => { // Subscribe
                c.log.append(gpa, 'S') catch {};
                n.sleep(n.subscribe_delay_ms);
                n.mutex.lockUncancelable(n.io);
                defer n.mutex.unlock(n.io);
                n.subscribes_seen += 1;
                if (n.silent_subscribes.contains(id)) return;
                var buf: [64]u8 = undefined;
                const b58 = types.encodeBase58(&buf, &id);
                const not_cached = n.not_cached_once.remove(id);
                if (n.keyless_next_subscribe) {
                    n.keyless_next_subscribe = false;
                    out.appendSlice(gpa, &[_]u8{ 1, 0, 0, 0, 9, 0, 0, 0 }) catch {};
                    appendBytes(gpa, &out, "something broke") catch {};
                } else if (if (not_cached) null else n.contracts.get(id)) |k| {
                    if (n.refused_subscribes.contains(id)) {
                        subscribeError(gpa, &out, id, k.code_hash, "refused");
                    } else if (!c.subs.contains(id) and c.subs.count() >= n.cap) {
                        subscribeError(gpa, &out, id, k.code_hash, "per-client subscription limit (500) reached");
                    } else {
                        c.subs.put(gpa, id, {}) catch {};
                        out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0 }) catch {};
                        out.appendSlice(gpa, &id) catch {};
                        out.appendSlice(gpa, &k.code_hash) catch {};
                        out.append(gpa, 1) catch {};
                    }
                } else {
                    var text: std.ArrayList(u8) = .empty;
                    defer text.deinit(gpa);
                    text.print(gpa, "Cannot subscribe to contract {s}: contract WASM/parameters not cached locally. PUT the contract or GET the contract before subscribing.", .{b58}) catch {};
                    out.appendSlice(gpa, &[_]u8{ 1, 0, 0, 0, 9, 0, 0, 0 }) catch {};
                    appendBytes(gpa, &out, text.items) catch {};
                }
                send(n.io, c, out.items);
            },
            else => {},
        }
    }

    fn subscribeError(gpa: Allocator, out: *std.ArrayList(u8), id: [32]u8, code: [32]u8, cause: []const u8) void {
        // Err(RequestError(ContractError(Subscribe { key, cause })))
        out.appendSlice(gpa, &[_]u8{ 1, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0 }) catch {};
        out.appendSlice(gpa, &id) catch {};
        out.appendSlice(gpa, &code) catch {};
        appendBytes(gpa, out, cause) catch {};
    }
};

fn appendBytes(gpa: Allocator, out: *std.ArrayList(u8), b: []const u8) !void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, b.len, .little);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, b);
}

fn handshake(io: Io, s: Io.net.Stream) bool {
    var rbuf: [4096]u8 = undefined;
    var r = s.reader(io, &rbuf);
    var key_buf: [64]u8 = undefined;
    var key: []const u8 = "";
    while (r.interface.takeDelimiterInclusive('\n')) |line| {
        const l = std.mem.trimEnd(u8, line, "\r\n");
        if (l.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(l, "sec-websocket-key:")) {
            const v = std.mem.trim(u8, l["sec-websocket-key:".len..], " ");
            @memcpy(key_buf[0..v.len], v);
            key = key_buf[0..v.len];
        }
    } else |_| return false;
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(key);
    sha1.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha1.final(&digest);
    var accept: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&accept, &digest);
    var wbuf: [512]u8 = undefined;
    var w = s.writer(io, &wbuf);
    w.interface.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&accept}) catch return false;
    w.interface.flush() catch return false;
    return true;
}

/// A client frame's payload (masked, possibly fragmented): a whole binary message, or null
/// for a control frame (a close ends the read with an error).
fn readClientMessage(gpa: Allocator, r: *Io.Reader) !?[]u8 {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(gpa);
    while (true) {
        const b = try r.takeArray(2);
        const opcode = b[0] & 0x0f;
        const fin = b[0] & 0x80 != 0;
        var len: u64 = b[1] & 0x7f;
        if (len == 126) len = std.mem.readInt(u16, try r.takeArray(2), .big) else if (len == 127) len = std.mem.readInt(u64, try r.takeArray(8), .big);
        const mask = (try r.takeArray(4)).*;
        const start = data.items.len;
        const dest = try data.addManyAsSlice(gpa, @intCast(len));
        try r.readSliceAll(dest);
        for (dest, 0..) |*x, i| x.* ^= mask[(start + i) % 4];
        if (opcode == 8) return error.Closed;
        if (opcode >= 8) {
            data.shrinkRetainingCapacity(start);
            if (data.items.len == 0) {
                data.deinit(gpa);
                return null;
            }
            continue;
        }
        if (fin) return try data.toOwnedSlice(gpa);
    }
}

fn send(io: Io, c: *FConn, payload: []const u8) void {
    sendFrame(io, c, 2, payload);
}

fn sendFrame(io: Io, c: *FConn, opcode: u8, payload: []const u8) void {
    c.write_mutex.lockUncancelable(io);
    defer c.write_mutex.unlock(io);
    var wbuf: [64 * 1024]u8 = undefined;
    var w = c.stream.writer(io, &wbuf);
    var head: [10]u8 = undefined;
    head[0] = 0x80 | opcode;
    var hl: usize = 2;
    if (payload.len < 126) {
        head[1] = @intCast(payload.len);
    } else if (payload.len <= 0xffff) {
        head[1] = 126;
        std.mem.writeInt(u16, head[2..4], @intCast(payload.len), .big);
        hl = 4;
    } else {
        head[1] = 127;
        std.mem.writeInt(u64, head[2..10], payload.len, .big);
        hl = 10;
    }
    w.interface.writeAll(head[0..hl]) catch return;
    w.interface.writeAll(payload) catch return;
    w.interface.flush() catch return;
}

// ---- helpers ----

const code_a: [32]u8 = @splat(0xaa);

fn contractOf(name: []const u8) hub.Contract {
    return .{ .code_hash = code_a, .parameters = name };
}

fn options(n: *FakeNode) hub.Options {
    return .{ .port = n.port(), .connect_timeout_ms = 2_000, .reconnect_fast_ms = 50, .silence_ms = 60_000 };
}

/// Runs the hub until `pred` holds or `ms` pass; events go to `seen`.
fn runUntil(h: *Hub, seen: *std.ArrayList(hub.Event), ms: i64, ctx: anytype, comptime pred: fn (@TypeOf(ctx), []const hub.Event) bool) !void {
    const end = h.now() + ms;
    while (!pred(ctx, seen.items)) {
        if (h.now() >= end) return error.TestTimedOut;
        if (h.next(@min(end, h.now() + 50))) |e| try seen.append(testing.allocator, e);
    }
}

fn freeEvents(seen: *std.ArrayList(hub.Event)) void {
    for (seen.items) |e| e.deinit(testing.allocator);
    seen.deinit(testing.allocator);
}

fn answerOf(seen: []const hub.Event, t: hub.Ticket) ?hub.Answer {
    for (seen) |e| if (e == .answer and e.answer.ticket == t) return e.answer.result;
    return null;
}

fn hasAnswer(t: hub.Ticket, seen: []const hub.Event) bool {
    return answerOf(seen, t) != null;
}

fn countChanged(seen: []const hub.Event, f: hub.Follow, catch_up: ?bool) usize {
    var k: usize = 0;
    for (seen) |e| if (e == .changed and e.changed.follow == f and (catch_up == null or e.changed.catch_up == catch_up.?)) {
        k += 1;
    };
    return k;
}

const delegate_wasm = "\x00asm-test-delegate";
const delegate_params = "app";

fn delegateKey() types.DelegateKey {
    return types.delegateKey(delegate_wasm, delegate_params);
}

// ---- D ----

test "D: one request in flight, in order; a delegate's answer, its failure's cause apart, the backoff" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    _ = try h.registerDelegate(delegate_wasm, delegate_params);
    const t1 = try h.send(delegateKey(), delegate_params, "one", 5_000);
    const t2 = try h.send(delegateKey(), delegate_params, "fail now", 5_000);
    n.rate_limit_next_message = false;
    try runUntil(h, &seen, 5_000, t2, hasAnswer);
    try testing.expectEqualStrings("re:one", answerOf(seen.items, t1).?.delegate.payloads[0]);
    const f = answerOf(seen.items, t2).?.failure;
    try testing.expectEqual(hub.Failure.Kind.node, f.kind);
    try testing.expectEqualStrings("the request names a record this delegate doesn't hold", f.cause);
    try testing.expect(std.mem.startsWith(u8, f.node_text, "OperationError: execution error, cause the request names"));
    // the node's backoff refusal
    n.rate_limit_next_message = true;
    const t3 = try h.send(delegateKey(), delegate_params, "three", 5_000);
    try runUntil(h, &seen, 5_000, t3, hasAnswer);
    const r = answerOf(seen.items, t3).?.failure;
    try testing.expectEqual(hub.Failure.Kind.rate_limited, r.kind);
    try testing.expectEqual(@as(?u64, 101), r.retry_after_ms);
    try testing.expect(r.transient);
    // the D's log: registration first, then the three messages, one at a time
    n.mutex.lockUncancelable(n.io);
    defer n.mutex.unlock(n.io);
    try testing.expectEqualStrings("RMMM", n.conns.items[0].log.items);
    try testing.expectEqual(@as(usize, 1), n.max_outstanding);
}

const Two = struct { a: hub.Ticket, b: hub.Ticket };
fn bothAnswered(t: Two, seen: []const hub.Event) bool {
    return hasAnswer(t.a, seen) and hasAnswer(t.b, seen);
}

test "D: a timeout closes D; the request is never sent again; the new D re-registers first" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    _ = try h.registerDelegate(delegate_wasm, delegate_params);
    const lost = try h.send(delegateKey(), delegate_params, "never", 300);
    const after = try h.send(delegateKey(), delegate_params, "after", 5_000);
    try runUntil(h, &seen, 5_000, Two{ .a = lost, .b = after }, bothAnswered);
    try testing.expectEqual(hub.Failure.Kind.timeout, answerOf(seen.items, lost).?.failure.kind);
    try testing.expectEqualStrings("re:after", answerOf(seen.items, after).?.delegate.payloads[0]);
    n.mutex.lockUncancelable(n.io);
    defer n.mutex.unlock(n.io);
    var nevers: usize = 0;
    for (n.messages_seen.items) |m| if (std.mem.eql(u8, m, "never")) {
        nevers += 1;
    };
    try testing.expectEqual(@as(usize, 1), nevers); // never re-sent
    // the second D: registered again before the message that waited
    try testing.expectEqual(@as(usize, 2), n.conns.items.len); // the fake node keeps the closed one
    try testing.expectEqualStrings("RM", n.conns.items[0].log.items);
    try testing.expectEqualStrings("RM", n.conns.items[1].log.items);
}

test "D: closeWindow drops D under a contract request still in flight just before the slot's end" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    _ = try h.registerDelegate(delegate_wasm, delegate_params);
    const id = contractOf("slow").id();
    try n.add(id, code_a, "x\n");
    n.get_delay_ms = 3_000;
    const slow = try h.get(id, 30_000);
    h.closeWindow(h.wallNow() + 1_400); // dropped at the end − 1 s
    const t0 = h.now();
    try runUntil(h, &seen, 5_000, slow, hasAnswer);
    const ms = h.now() - t0;
    try testing.expect(ms >= 300 and ms < 2_000);
    try testing.expectEqual(hub.Failure.Kind.timeout, answerOf(seen.items, slow).?.failure.kind);
    n.get_delay_ms = 0;
    const round = try h.send(delegateKey(), delegate_params, "round", 5_000);
    try runUntil(h, &seen, 5_000, round, hasAnswer);
    try testing.expectEqualStrings("re:round", answerOf(seen.items, round).?.delegate.payloads[0]);
}

// ---- P ----

test "P: a probe's timeout leaves an orphan whose late answer is dropped; missing is null" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    const id = contractOf("p").id();
    try n.add(id, code_a, "a\n");
    n.get_delay_ms = 600;
    const late = try h.probe(id, 200);
    try runUntil(h, &seen, 5_000, late, hasAnswer);
    try testing.expectEqual(hub.Failure.Kind.timeout, answerOf(seen.items, late).?.failure.kind);
    // its answer comes at ~600 ms: dropped, and P stays
    const end = h.now() + 800;
    while (h.now() < end) if (h.next(end)) |e| try seen.append(testing.allocator, e);
    try testing.expectEqual(@as(u64, 1), h.late_dropped);
    n.get_delay_ms = 0;
    const missing = try h.probe(contractOf("nobody").id(), 2_000);
    const there = try h.probe(id, 2_000);
    try runUntil(h, &seen, 5_000, Two{ .a = missing, .b = there }, bothAnswered);
    try testing.expect(answerOf(seen.items, missing).?.state == null);
    try testing.expectEqualStrings("a\n", answerOf(seen.items, there).?.state.?);
}

// ---- S and the Follower ----

fn changedOnce(f: hub.Follow, seen: []const hub.Event) bool {
    return countChanged(seen, f, null) >= 1;
}

const FollowAt = struct { f: hub.Follow, n: usize };
fn changedN(x: FollowAt, seen: []const hub.Event) bool {
    return countChanged(seen, x.f, null) >= x.n;
}

test "S: a follow's copy, merged by deltas; a repeated push is no change; a slow D blocks neither P nor S" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    _ = try h.registerDelegate(delegate_wasm, delegate_params);
    const c = contractOf("close");
    try n.add(c.id(), code_a, "a\n");
    n.message_delay_ms = 1_500; // a delegate call that takes a while
    const slow = try h.send(delegateKey(), delegate_params, "round", 10_000);
    const f = try h.follow(c, .{ .first = true });
    const p = try h.probe(c.id(), 5_000);
    try runUntil(h, &seen, 5_000, f, changedOnce);
    try runUntil(h, &seen, 5_000, p, hasAnswer);
    try testing.expect(answerOf(seen.items, slow) == null); // S and P answered while D waited
    try testing.expectEqualStrings("a\n", h.copy(f).?);
    // wait until it is live (subscribed), then a push, twice (against an older summary)
    const sub_end = h.now() + 2_000;
    while (h.now() < sub_end) {
        if (h.next(h.now() + 20)) |e| try seen.append(testing.allocator, e);
        n.mutex.lockUncancelable(n.io);
        var subscribed = false;
        for (n.conns.items) |fc| if (fc.subs.contains(c.id())) {
            subscribed = true;
        };
        n.mutex.unlock(n.io);
        if (subscribed) break;
    }
    try n.change(c.id(), "b\n", 2);
    try runUntil(h, &seen, 5_000, FollowAt{ .f = f, .n = 2 }, changedN);
    const quiet_end = h.now() + 300;
    while (h.now() < quiet_end) if (h.next(quiet_end)) |e| try seen.append(testing.allocator, e);
    try testing.expectEqual(@as(usize, 2), countChanged(seen.items, f, null)); // the first state, then b once
    try testing.expectEqualStrings("a\nb\n", h.copy(f).?);
    try runUntil(h, &seen, 5_000, slow, hasAnswer);
}

test "S: Subscribes pipelined, up to 8 in flight on one S" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    n.subscribe_delay_ms = 50;
    var names: [20][8]u8 = undefined;
    var fs: [20]hub.Follow = undefined;
    for (&names, &fs, 0..) |*name, *f, i| {
        _ = std.fmt.bufPrint(name, "c{d:0>7}", .{i}) catch unreachable;
        try n.add(contractOf(name).id(), code_a, "x\n");
        f.* = try h.follow(contractOf(name), .{});
    }
    const end = h.now() + 10_000;
    while (h.now() < end) {
        if (h.next(h.now() + 50)) |e| try seen.append(testing.allocator, e);
        var c: [4]hub.Count = undefined;
        n.mutex.lockUncancelable(n.io);
        const subs = if (n.conns.items.len > 0) blk: {
            var k: u32 = 0;
            for (n.conns.items) |fc| k += fc.subs.count();
            break :blk k;
        } else 0;
        n.mutex.unlock(n.io);
        _ = h.counts(&c);
        if (subs == 20) break;
    }
    try testing.expect(n.max_outstanding >= 4 and n.max_outstanding <= 8);
    for (fs) |f| try testing.expect(h.copy(f) != null);
}

test "S: the node's cap refusal marks the S full and the follow moves to a new S" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    var o = options(n);
    o.max_per_subscription_connection = 10; // above the fake node's cap of 3
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    n.cap = 3;
    var names: [5][2]u8 = undefined;
    for (&names, 0..) |*name, i| {
        name.* = .{ 'k', '0' + @as(u8, @intCast(i)) };
        try n.add(contractOf(name).id(), code_a, "x\n");
        _ = try h.follow(contractOf(name), .{});
    }
    // until the node holds all 5 and the Hub has read every answer (a Subscribe counts as live
    // only once `next` reads the node's answer, which can come after the node registered it)
    const end = h.now() + 5_000;
    var total: u32 = 0;
    var live: u32 = 0;
    var c: [4]hub.Count = undefined;
    while (h.now() < end and (total < 5 or live < 5)) {
        if (h.next(h.now() + 50)) |e| try seen.append(testing.allocator, e);
        n.mutex.lockUncancelable(n.io);
        total = 0;
        for (n.conns.items) |fc| total += fc.subs.count();
        n.mutex.unlock(n.io);
        live = 0;
        for (h.counts(&c)) |k| live += k.live;
    }
    try testing.expectEqual(@as(u32, 5), total);
    const counts = h.counts(&c);
    try testing.expectEqual(@as(usize, 2), counts.len);
    try testing.expect(counts[0].full);
    try testing.expectEqual(@as(u32, 3), counts[0].live);
    try testing.expectEqual(@as(u32, 3), counts[0].assigned);
    try testing.expectEqual(@as(u32, 2), counts[1].live);
}

test "S: a reconnect subscribes again and catches up what changed while it was down" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    const c = contractOf("inbox");
    try n.add(c.id(), code_a, "a\n");
    const f = try h.follow(c, .{});
    try runUntil(h, &seen, 5_000, f, changedOnce);
    // the node restarts; a change lands while nobody is subscribed
    n.down = true;
    n.dropAll();
    try n.change(c.id(), "z\n", 1);
    const gap_end = h.now() + 300;
    while (h.now() < gap_end) if (h.next(gap_end)) |e| try seen.append(testing.allocator, e);
    n.down = false;
    const CatchUp = struct {
        fn pred(x: hub.Follow, s: []const hub.Event) bool {
            return countChanged(s, x, true) >= 1;
        }
    };
    try runUntil(h, &seen, 10_000, f, CatchUp.pred);
    try testing.expectEqualStrings("a\nz\n", h.copy(f).?);
}

test "S: an error naming nothing closes that S; its follows come back; a keyed refusal counts toward lost" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    var o = options(n);
    o.follow_lost_after = 3;
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    const a = contractOf("a");
    const b = contractOf("b");
    try n.add(a.id(), code_a, "a\n");
    try n.add(b.id(), code_a, "b\n");
    try n.refused_subscribes.put(n.gpa, b.id(), {});
    n.keyless_next_subscribe = true;
    const fa = try h.follow(a, .{});
    const fb = try h.follow(b, .{});
    const Lost = struct {
        fn pred(x: hub.Follow, s: []const hub.Event) bool {
            for (s) |e| if (e == .follow_lost and e.follow_lost == x) return true;
            return false;
        }
    };
    try runUntil(h, &seen, 20_000, fb, Lost.pred);
    var down_keyless = false;
    for (seen.items) |e| if (e == .connection and e.connection.role == .s and !e.connection.up and e.connection.why == .keyless_error) {
        down_keyless = true;
    };
    try testing.expect(down_keyless);
    const end = h.now() + 3_000;
    while (h.now() < end) {
        if (h.next(h.now() + 50)) |e| try seen.append(testing.allocator, e);
        n.mutex.lockUncancelable(n.io);
        var live = false;
        for (n.conns.items) |fc| if (fc.subs.contains(a.id())) {
            live = true;
        };
        n.mutex.unlock(n.io);
        if (live) break;
    }
    try testing.expectEqualStrings("a\n", h.copy(fa).?);
}

test "S: a contract the node lacks is asked for again until it's there" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    const c = contractOf("later");
    const f = try h.follow(c, .{});
    const end = h.now() + 400;
    while (h.now() < end) if (h.next(end)) |e| try seen.append(testing.allocator, e);
    try testing.expect(h.copy(f) == null);
    try n.add(c.id(), code_a, "here\n");
    try runUntil(h, &seen, 5_000, f, changedOnce);
    try testing.expectEqualStrings("here\n", h.copy(f).?);
}

// ---- connections ----

test "grant refused (4401): every connection stops, requests fail, nothing reconnects" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    n.close_with = 4401;
    var o = options(n);
    o.auth_token = "tok";
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    const t = try h.get(contractOf("x").id(), 5_000);
    try runUntil(h, &seen, 5_000, t, hasAnswer);
    try testing.expectEqual(hub.Failure.Kind.grant_invalid, answerOf(seen.items, t).?.failure.kind);
    const accepted = n.accepted;
    const end = h.now() + 500;
    while (h.now() < end) if (h.next(end)) |e| try seen.append(testing.allocator, e);
    try testing.expectEqual(accepted, n.accepted); // no reconnect
    const t2 = try h.send(delegateKey(), delegate_params, "x", 1_000);
    try runUntil(h, &seen, 1_000, t2, hasAnswer);
    try testing.expectEqual(hub.Failure.Kind.grant_invalid, answerOf(seen.items, t2).?.failure.kind);
}

test "a silent connection is closed and opened again" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    var o = options(n);
    o.silence_ms = 1_500;
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    const t = try h.get(contractOf("x").id(), 5_000);
    try runUntil(h, &seen, 5_000, t, hasAnswer);
    const Silent = struct {
        fn pred(_: void, s: []const hub.Event) bool {
            for (s) |e| if (e == .connection and !e.connection.up and e.connection.why == .silent) return true;
            return false;
        }
    };
    try runUntil(h, &seen, 5_000, {}, Silent.pred);
}

test "1,000 connection drops: the reader is shut down, joined, then closed each time; no leak" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    const fds_before = openFds();
    for (0..1_000) |i| {
        const t = try h.get(contractOf("x").id(), 5_000);
        try runUntil(h, &seen, 5_000, t, hasAnswer);
        n.dropAll();
        const Down = struct {
            fn pred(k: usize, s: []const hub.Event) bool {
                var downs: usize = 0;
                for (s) |e| if (e == .connection and !e.connection.up) {
                    downs += 1;
                };
                return downs > k;
            }
        };
        try runUntil(h, &seen, 5_000, i, Down.pred);
        if (seen.items.len > 64) { // keep the list short; the counts above only need the tail
            for (seen.items) |e| e.deinit(testing.allocator);
            seen.clearRetainingCapacity();
            try seen.append(testing.allocator, .{ .connection = .{ .role = .d, .index = 0, .up = false, .why = .closed } });
            var pad: usize = 0;
            while (pad < i) : (pad += 1) try seen.append(testing.allocator, .{ .connection = .{ .role = .d, .index = 0, .up = false, .why = .closed } });
        }
    }
    // every close: shut down, join, close (s j c), in that order
    const log = h.close_log.items;
    try testing.expect(log.len >= 3 * 1_000);
    var i: usize = 0;
    while (i + 3 <= log.len) : (i += 3) try testing.expectEqualStrings("sjc", log[i..][0..3]);
    if (fds_before) |before| try testing.expect(openFds().? <= before + 8);
}

fn openFds() ?usize {
    var dir = Io.Dir.cwd().openDir(testing.io, "/dev/fd", .{ .iterate = true }) catch return null;
    defer dir.close(testing.io);
    var it = dir.iterate();
    var k: usize = 0;
    while (it.next(testing.io) catch return null) |_| k += 1;
    return k;
}

test "a 16 MiB put while the node writes 16 MiB without reading: no deadlock" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    n.hello_bytes = 16 << 20;
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    const big = try testing.allocator.alloc(u8, 16 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    const t = try h.put("\x00asm-contract", "params", big, 30_000);
    try runUntil(h, &seen, 30_000, t, hasAnswer);
    try testing.expect(answerOf(seen.items, t).? == .put);
}

test "deadlines equal to arrivals: no event is lost" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var answered: usize = 0;
    _ = try h.registerDelegate(delegate_wasm, delegate_params);
    for (0..200) |_| _ = try h.send(delegateKey(), delegate_params, "m", 5_000);
    const end = h.now() + 20_000;
    while (answered < 200 and h.now() < end) {
        if (h.next(h.now())) |e| { // a deadline of now: return at once if nothing is there
            if (e == .answer) answered += 1;
            e.deinit(testing.allocator);
        }
    }
    try testing.expectEqual(@as(usize, 200), answered);
}

test "interrupt from another thread: a waiting next returns null at once; events stay queued" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    // the connections' events first, so the waits below have nothing else to return
    const settle = h.now() + 500;
    while (h.next(settle)) |e| e.deinit(testing.allocator);
    // one before the wait: the next `next` returns at once
    h.interrupt();
    const t0 = h.now();
    try testing.expect(h.next(t0 + 10_000) == null);
    try testing.expect(h.now() - t0 < 1_000);
    // one during the wait, from another thread
    const Waker = struct {
        fn run(hb: *Hub, io: Io) void {
            io.sleep(.fromMilliseconds(100), .awake) catch {};
            hb.interrupt();
        }
    };
    var w = try testing.io.concurrent(Waker.run, .{ h, testing.io });
    const t1 = h.now();
    const woke = h.next(t1 + 10_000);
    w.await(testing.io);
    if (woke) |e| e.deinit(testing.allocator);
    try testing.expect(woke == null);
    try testing.expect(h.now() - t1 < 5_000);
    // the interrupt is taken once: events after it come as before
    _ = try h.registerDelegate(delegate_wasm, delegate_params);
    const end = h.now() + 10_000;
    var registered = false;
    while (!registered and h.now() < end) {
        if (h.next(end)) |e| {
            if (e == .answer and e.answer.result == .registered) registered = true;
            e.deinit(testing.allocator);
        }
    }
    try testing.expect(registered);
}

test "causeOf: the delegate's words inside the node's wrapping (a recorded 0.2.173 frame)" {
    // Err(OperationError { cause }) as freenet 0.2.173 sent it for a delegate's failure
    const frame = [_]u8{ 1, 0, 0, 0, 9, 0, 0, 0 } ++ [_]u8{ 76, 0, 0, 0, 0, 0, 0, 0 } ++ "execution error, cause the request names a record this delegate doesn't hold".*;
    const res = try client.decodeMessage(&frame);
    try testing.expectEqualStrings("the request names a record this delegate doesn't hold", hub.causeOf(res.failure.cause));
    try testing.expectEqualStrings("plain", hub.causeOf("plain"));
}

fn subscribedAnywhere(n: *FakeNode, id: [32]u8) bool {
    n.mutex.lockUncancelable(n.io);
    defer n.mutex.unlock(n.io);
    for (n.conns.items) |fc| if (fc.subs.contains(id)) return true;
    return false;
}

fn sDowns(seen: []const hub.Event) usize {
    var k: usize = 0;
    for (seen) |e| if (e == .connection and e.connection.role == .s and !e.connection.up) {
        k += 1;
    };
    return k;
}

test "S: a \"not cached\" refusal gets a get, then subscribes again" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    const c = contractOf("evicted");
    try n.add(c.id(), code_a, "a\n");
    try n.not_cached_once.put(n.gpa, c.id(), {});
    const f = try h.follow(c, .{});
    const end = h.now() + 5_000;
    while (h.now() < end and !subscribedAnywhere(n, c.id())) if (h.next(h.now() + 50)) |e| try seen.append(testing.allocator, e);
    try testing.expect(subscribedAnywhere(n, c.id()));
    n.mutex.lockUncancelable(n.io);
    const log = n.conns.items[0].log.items;
    try testing.expectEqualStrings("GSGS", log); // get, refused Subscribe, get, Subscribe
    n.mutex.unlock(n.io);
    try testing.expectEqual(@as(usize, 0), sDowns(seen.items)); // a keyed refusal: the S stays
    try testing.expectEqualStrings("a\n", h.copy(f).?);
}

test "S: a timed-out Subscribe leaves an orphan; its late answer goes to it, the S stays" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    var o = options(n);
    o.subscribe_timeout_ms = 300;
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    const c = contractOf("slow-sub");
    try n.add(c.id(), code_a, "a\n");
    n.subscribe_delay_ms = 500;
    const f = try h.follow(c, .{});
    try runUntil(h, &seen, 5_000, f, changedOnce);
    const end = h.now() + 1_200;
    while (h.now() < end) if (h.next(end)) |e| try seen.append(testing.allocator, e);
    try testing.expect(h.late_dropped >= 1);
    try testing.expectEqual(@as(usize, 0), sDowns(seen.items));
    n.subscribe_delay_ms = 0;
    const live_end = h.now() + 5_000;
    while (h.now() < live_end and !subscribedAnywhere(n, c.id())) if (h.next(h.now() + 50)) |e| try seen.append(testing.allocator, e);
    try testing.expect(subscribedAnywhere(n, c.id()));
}

test "S: 60 follows at 50 ms a Subscribe, 3 never answered: the rest live, the S never restarted, the 3 lost" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    var o = options(n);
    o.subscribe_timeout_ms = 400;
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    n.subscribe_delay_ms = 50;
    var names: [60][4]u8 = undefined;
    var ids: [60][32]u8 = undefined;
    for (&names, &ids, 0..) |*name, *id, i| {
        _ = std.fmt.bufPrint(name, "f{d:0>3}", .{i}) catch unreachable;
        id.* = contractOf(name).id();
        try n.add(id.*, code_a, "x\n");
        if (i % 20 == 7) try n.silent_subscribes.put(n.gpa, id.*, {});
        _ = try h.follow(contractOf(name), .{});
    }
    const Lost3 = struct {
        fn pred(_: void, s: []const hub.Event) bool {
            var k: usize = 0;
            for (s) |e| if (e == .follow_lost) {
                k += 1;
            };
            return k >= 3;
        }
    };
    try runUntil(h, &seen, 60_000, {}, Lost3.pred);
    for (ids, 0..) |id, i| try testing.expectEqual(i % 20 != 7, subscribedAnywhere(n, id));
    try testing.expectEqual(@as(usize, 0), sDowns(seen.items));
}

test "S: the hourly read replaces a copy that missed a change" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    var o = options(n);
    o.full_read_ms = 500;
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    const c = contractOf("lossy");
    try n.add(c.id(), code_a, "a\n");
    const f = try h.follow(c, .{});
    try runUntil(h, &seen, 5_000, f, changedOnce);
    try n.add(c.id(), code_a, "a\nmissed\n"); // a push the node never sent
    try runUntil(h, &seen, 5_000, FollowAt{ .f = f, .n = 2 }, changedN);
    try testing.expectEqualStrings("a\nmissed\n", h.copy(f).?);
    try testing.expectEqual(@as(u64, 1), h.full_read_differences);
}

test "P: 100 probes never answered: each times out, the orphans go after orphan_ms, S untouched" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    var o = options(n);
    o.orphan_ms = 300;
    const h = try Hub.init(testing.allocator, testing.io, o);
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    try h.link(code_a, .of(follow.TestLines));
    const c = contractOf("followed");
    try n.add(c.id(), code_a, "a\n");
    const f = try h.follow(c, .{});
    var tickets: [100]hub.Ticket = undefined;
    var names: [100][4]u8 = undefined;
    for (&names, &tickets, 0..) |*name, *t, i| {
        _ = std.fmt.bufPrint(name, "q{d:0>3}", .{i}) catch unreachable;
        try n.silent_gets.put(n.gpa, contractOf(name).id(), {});
        t.* = try h.probe(contractOf(name).id(), 100);
    }
    const All = struct {
        fn pred(ts: []const hub.Ticket, s: []const hub.Event) bool {
            for (ts) |t| if (!hasAnswer(t, s)) return false;
            return true;
        }
    };
    try runUntil(h, &seen, 30_000, @as([]const hub.Ticket, &tickets), All.pred);
    for (tickets) |t| try testing.expectEqual(hub.Failure.Kind.timeout, answerOf(seen.items, t).?.failure.kind);
    const end = h.now() + 500;
    while (h.now() < end) if (h.next(end)) |e| try seen.append(testing.allocator, e);
    try testing.expectEqual(@as(usize, 0), h.p.orphans.items.len);
    try testing.expectEqual(@as(usize, 0), sDowns(seen.items));
    try testing.expectEqualStrings("a\n", h.copy(f).?);
}

test "the node's auth word before a grant close is never a request's answer" {
    const n = try FakeNode.start(testing.allocator, testing.io);
    defer n.stop();
    const h = try Hub.init(testing.allocator, testing.io, options(n));
    defer h.deinit();
    var seen: std.ArrayList(hub.Event) = .empty;
    defer freeEvents(&seen);
    const t0 = try h.get(contractOf("x").id(), 5_000);
    try runUntil(h, &seen, 5_000, t0, hasAnswer);
    // the get in flight, then the node's auth word arrives: not its answer
    n.get_delay_ms = 400;
    const t = try h.get(contractOf("x").id(), 5_000);
    n.mutex.lockUncancelable(n.io);
    const fc = n.conns.items[0];
    n.mutex.unlock(n.io);
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(testing.allocator);
    try msg.appendSlice(testing.allocator, &[_]u8{ 1, 0, 0, 0, 6, 0, 0, 0 });
    try appendBytes(testing.allocator, &msg, "AUTH_TOKEN_INVALID: the grant was revoked");
    send(n.io, fc, msg.items);
    try runUntil(h, &seen, 5_000, t, hasAnswer);
    try testing.expect(answerOf(seen.items, t).?.state == null); // the get's own answer (missing)
}
