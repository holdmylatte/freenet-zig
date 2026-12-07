//! App grants (freenet 0.2.167 and later, freenet-core #6130): a native program asks the node
//! to act as one web app, the user approves on a page the node draws, and the program gets a
//! token. Sent on the WebSocket upgrade (`client.Options.auth_token`), the token makes the
//! node attest the connection as the app's own page (`MessageOrigin::WebApp(<app>)`): the
//! app's delegates let it in (`Delegate.requireApp`) and their secrets are the page's.
//!
//!     var node: freenet.grants.Node = .{ .port = 7509 };
//!     const pending = try node.request(gpa, io, app_id, "my-tool on this computer");
//!     defer pending.deinit(gpa);
//!     // show pending.approve_url to the user, then:
//!     const answer = try node.wait(gpa, io, pending, {}, struct {
//!         fn f(_: void, _: freenet.grants.Poll) void {}
//!     }.f);
//!     defer answer.deinit(gpa);
//!     switch (answer) { .approved => |token| try freenet.grants.saveToken(io, dir, "grant", token), ... }
//!
//! The flow (freenet-core `server/client_api/app_grants.rs`): `POST /v1/app-grants/request`
//! gives a request id (the program's alone) and an approval link (for the user); the program
//! long-polls `GET /v1/app-grants/request/<id>` (each poll waits up to 30 s) until the user
//! answers. The request lives 10 minutes; a lost answer can be collected again with the same
//! id until the token is first used. A token is base58 and the node stores only its hash, so
//! **write it (`saveToken`) before its first use**: a token used and then lost leaves a grant
//! the user must revoke.
//!
//! Limits: grants work only on a direct loopback connection (the program runs on the node's
//! machine; a tunnel like `ssh -L` is loopback to the node). Any local process can request and
//! approve a grant itself (the approval page is plain loopback HTTP): a grant defends against
//! web pages, not against programs running on the machine. A node holds at most 64 grants.
//! Revoking a grant (the node's Apps and permissions page) closes its connections with 4401.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const client = @import("client.zig");
const types = @import("types.zig");

pub const Error = error{
    /// The node refused the request (see `Node.lastError`): not loopback, a bad app id, too
    /// many requests waiting (16), and so on.
    Refused,
    /// The node already holds its 64 grants: the user must revoke one first.
    GrantLimit,
    /// The node can't take grant requests right now (starting): ask again shortly.
    NodeNotReady,
    /// This node serves no app grants (before freenet 0.2.167).
    Unsupported,
    /// An answer that isn't what the node's grant endpoints send.
    BadAnswer,
};

/// A grant request waiting for the user (`Node.request`).
pub const Pending = struct {
    /// The program's handle on the request; never shown to the user or put in a browser.
    request_id: []u8,
    /// The page the user opens to answer (on the node's machine, or through a tunnel).
    approve_url: []u8,
    expires_in_secs: u64,

    pub fn deinit(p: Pending, gpa: Allocator) void {
        gpa.free(p.request_id);
        gpa.free(p.approve_url);
    }
};

/// One poll's answer (`Node.poll`).
pub const Poll = union(enum) {
    /// No answer yet: poll again.
    pending,
    /// Approved: the token (owned). Write it before using it (`saveToken`).
    approved: []u8,
    /// The user said no.
    denied,
    /// The node holds its 64 grants: keep polling while the user revokes one.
    grant_limit,
    /// The node couldn't store the grant just now: keep polling.
    unavailable,
    /// Unknown, expired, revoked or already used: start over with a new request.
    gone,

    pub fn deinit(p: Poll, gpa: Allocator) void {
        if (p == .approved) gpa.free(p.approved);
    }
};

/// The node's grant endpoints, at `host:port` (loopback: the node refuses anything else).
pub const Node = struct {
    /// Also the authority of the approval link the node builds: the address the user opens.
    host: []const u8 = "127.0.0.1",
    port: u16 = 7509,
    /// For each exchange; a poll is answered within 30 s by the node.
    timeout: Io.Duration = .fromSeconds(45),
    error_buf: [300]u8 = undefined,
    error_len: usize = 0,

    /// What the node said when a call failed with one of `Error`'s refusals.
    pub fn lastError(n: *const Node) []const u8 {
        return n.error_buf[0..n.error_len];
    }

    /// Asks the node for a grant to act as the web app `app` (the app's contract instance id,
    /// as the node and freenet-pack name it: BLAKE3 of the web container's code hash and the
    /// publisher's key). `client_name` is shown to the user, marked unverified
    /// (`clientName` makes one the node keeps whole).
    pub fn request(n: *Node, gpa: Allocator, io: Io, app: types.ContractInstanceId, client_name: []const u8) !Pending {
        var b58: [64]u8 = undefined;
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .app = types.encodeBase58(&b58, &app), .client_name = client_name }, .{});
        defer gpa.free(body);
        const answer = try client.httpExchange(gpa, io, n.host, n.port, "POST", "/v1/app-grants/request", body, n.timeout);
        defer answer.deinit(gpa);
        switch (answer.status) {
            200 => {},
            404 => return n.refuse(answer, error.Unsupported),
            409 => return n.refuse(answer, error.GrantLimit),
            503 => return n.refuse(answer, error.NodeNotReady),
            else => return n.refuse(answer, error.Refused),
        }
        const Answer = struct { request_id: []const u8, approve_url: []const u8, expires_in_secs: u64 };
        const parsed = std.json.parseFromSlice(Answer, gpa, answer.body, .{ .ignore_unknown_fields = true }) catch return error.BadAnswer;
        defer parsed.deinit();
        const request_id = try gpa.dupe(u8, parsed.value.request_id);
        errdefer gpa.free(request_id);
        return .{ .request_id = request_id, .approve_url = try gpa.dupe(u8, parsed.value.approve_url), .expires_in_secs = parsed.value.expires_in_secs };
    }

    /// One long poll: waits up to 30 s on the node for the user's answer.
    pub fn poll(n: *Node, gpa: Allocator, io: Io, request_id: []const u8) !Poll {
        for (request_id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.BadAnswer;
        var path_buf: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/v1/app-grants/request/{s}", .{request_id}) catch return error.BadAnswer;
        const answer = try client.httpExchange(gpa, io, n.host, n.port, "GET", path, null, n.timeout);
        defer answer.deinit(gpa);
        switch (answer.status) {
            200, 202, 409 => {},
            404 => return .gone,
            503 => return .unavailable,
            else => return n.refuse(answer, error.Refused),
        }
        const Answer = struct { status: []const u8, token: ?[]const u8 = null };
        const parsed = std.json.parseFromSlice(Answer, gpa, answer.body, .{ .ignore_unknown_fields = true }) catch return error.BadAnswer;
        defer parsed.deinit();
        const status = parsed.value.status;
        if (std.mem.eql(u8, status, "pending")) return .pending;
        if (std.mem.eql(u8, status, "denied")) return .denied;
        if (std.mem.eql(u8, status, "grant_limit")) return .grant_limit;
        if (std.mem.eql(u8, status, "approved")) {
            const token = parsed.value.token orelse return error.BadAnswer;
            if (!isToken(token)) return error.BadAnswer;
            return .{ .approved = try gpa.dupe(u8, token) };
        }
        return error.BadAnswer;
    }

    /// Polls until the user answers or the request expires (`.gone`), calling
    /// `on_wait(context, answer)` after each poll that isn't the end (`.pending`,
    /// `.grant_limit`, `.unavailable`): to say the program is still waiting. The node paces
    /// the polls (each waits on it); a poll that fails on the network is tried again after a
    /// second, until the expiry.
    pub fn wait(n: *Node, gpa: Allocator, io: Io, pending: Pending, context: anytype, comptime on_wait: fn (@TypeOf(context), Poll) void) !Poll {
        const ends = Io.Timestamp.now(io, .awake).toMilliseconds() + @as(i64, @intCast(pending.expires_in_secs)) * 1000;
        while (Io.Timestamp.now(io, .awake).toMilliseconds() < ends) {
            const answer = n.poll(gpa, io, pending.request_id) catch |err| switch (err) {
                error.Refused, error.BadAnswer, error.OutOfMemory => return err,
                else => { // the node restarting, a timeout: the request outlives it
                    io.sleep(.fromSeconds(1), .awake) catch {};
                    continue;
                },
            };
            switch (answer) {
                .pending, .grant_limit, .unavailable => on_wait(context, answer),
                else => return answer,
            }
        }
        return .gone;
    }

    fn refuse(n: *Node, answer: client.HttpAnswer, err: Error) Error {
        const text = std.mem.trim(u8, answer.body, " \t\r\n");
        n.error_len = if (std.fmt.bufPrint(&n.error_buf, "{d}: {s}", .{ answer.status, text[0..@min(text.len, 256)] })) |s| s.len else |_| 0;
        return err;
    }
};

/// A `client_name` the node keeps whole: printable ASCII, at most 64 characters (the node
/// sanitizes and cuts what it gets: freenet-core `native_grants.rs`). Writes into `buf`.
pub fn clientName(buf: *[64]u8, text: []const u8) []const u8 {
    var n: usize = 0;
    for (text) |ch| {
        if (n == buf.len) break;
        buf[n] = if (ch >= ' ' and ch < 0x7f) ch else '?';
        n += 1;
    }
    return std.mem.trim(u8, buf[0..n], " ");
}

const base58_alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

/// Whether `token` looks like a grant token: base58 (32 bytes from the OS, encoded: 43 or 44
/// characters on freenet 0.2.167; any length up to 128 is taken).
pub fn isToken(token: []const u8) bool {
    if (token.len == 0 or token.len > 128) return false;
    for (token) |ch| if (std.mem.indexOfScalar(u8, base58_alphabet, ch) == null) return false;
    return true;
}

pub const TokenFileError = error{
    /// The token file can be read by others than its owner (group or other permission
    /// bits): refused, as a key would be. Fix its permissions (`chmod 600`) or approve again.
    TokenFileNotPrivate,
    /// The file doesn't hold a token.
    BadTokenFile,
};

/// The token file's permissions: owner read and write only (POSIX). On Windows the file gets
/// the directory's ACL: give the app's state directory an owner-only ACL.
const private_file: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;

/// Writes `token` to `dir/sub_path` as a private file (0600), all of it or nothing: a fresh
/// temporary file beside it, synced, then renamed over. Call it before the token's first use.
pub fn saveToken(io: Io, dir: Io.Dir, sub_path: []const u8, token: []const u8) !void {
    if (!isToken(token)) return error.BadTokenFile;
    var tmp_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{sub_path}) catch return error.NameTooLong;
    // a leftover temporary file may have other permissions: created anew, never reused
    dir.deleteFile(io, tmp) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    {
        const file = try dir.createFile(io, tmp, .{ .exclusive = true, .permissions = private_file });
        defer file.close(io);
        try file.writeStreamingAll(io, token);
        try file.sync(io);
    }
    try Io.Dir.rename(dir, tmp, dir, sub_path, io);
}

/// The token in `dir/sub_path` (owned), or null if there is no file. Refuses a file others
/// can read (`TokenFileNotPrivate`, POSIX).
pub fn loadToken(gpa: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8) !?[]u8 {
    const file = dir.openFile(io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    if (@hasDecl(Io.File.Permissions, "toMode")) {
        const st = try file.stat(io);
        if (st.permissions.toMode() & 0o077 != 0) return error.TokenFileNotPrivate;
    }
    var buf: [256]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    const token = std.mem.trim(u8, buf[0..n], " \t\r\n");
    if (!isToken(token)) return error.BadTokenFile;
    return try gpa.dupe(u8, token);
}

// ---- tests ----

const testing = std.testing;

/// A grant endpoint on a loopback socket: answers each connection with the next of `answers`
/// (status, body), keeping the requests it read.
const FakeGrants = struct {
    server: Io.net.Server,
    answers: []const struct { u16, []const u8 },
    requests: [4][1024]u8 = undefined,
    request_lens: [4]usize = @splat(0),

    fn run(f: *FakeGrants, io: Io) void {
        for (f.answers, 0..) |a, i| {
            const s = f.server.accept(io) catch return;
            defer s.close(io);
            var rbuf: [2048]u8 = undefined;
            var r = s.reader(io, &rbuf);
            var len: usize = 0;
            var body_len: usize = 0;
            while (r.interface.takeDelimiterInclusive('\n')) |line| {
                const k = @min(line.len, f.requests[i].len - len);
                @memcpy(f.requests[i][len..][0..k], line[0..k]);
                len += k;
                const l = std.mem.trimEnd(u8, line, "\r\n");
                if (l.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(l, "content-length:")) body_len = std.fmt.parseInt(usize, std.mem.trim(u8, l[15..], " "), 10) catch 0;
            } else |_| return;
            const body = r.interface.take(body_len) catch return;
            const k = @min(body.len, f.requests[i].len - len);
            @memcpy(f.requests[i][len..][0..k], body[0..k]);
            f.request_lens[i] = len + k;
            var wbuf: [1024]u8 = undefined;
            var w = s.writer(io, &wbuf);
            w.interface.print("HTTP/1.1 {d} X\r\ncontent-type: application/json\r\ncache-control: no-store\r\ncontent-length: {d}\r\n\r\n{s}", .{ a[0], a[1].len, a[1] }) catch return;
            w.interface.flush() catch return;
        }
    }

    fn request(f: *const FakeGrants, i: usize) []const u8 {
        return f.requests[i][0..f.request_lens[i]];
    }
};

test "grants: a request, polls, the token" {
    const io = testing.io;
    var addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var fake: FakeGrants = .{ .server = try addr.listen(io, .{}), .answers = &.{
        .{ 200, "{\"request_id\":\"r3q\",\"approve_url\":\"http://127.0.0.1:7509/v1/app-grants/approve/ap\",\"expires_in_secs\":600}" },
        .{ 202, "{\"status\":\"pending\"}" },
        .{ 409, "{\"status\":\"grant_limit\"}" },
        .{ 200, "{\"status\":\"approved\",\"app\":\"x\",\"token\":\"mesEx6TenMFTtLnTMapXYpBDXpQ1RZ7Z4SA2pAZbnBi\"}" },
    } };
    defer fake.server.deinit(io);
    var task = try io.concurrent(FakeGrants.run, .{ &fake, io });
    defer task.cancel(io);
    var node: Node = .{ .port = fake.server.socket.address.getPort(), .timeout = .fromSeconds(5) };
    const app: types.ContractInstanceId = @splat(9);
    var name_buf: [64]u8 = undefined;
    const pending = try node.request(testing.allocator, io, app, clientName(&name_buf, "example-app 1 on a\nhost"));
    defer pending.deinit(testing.allocator);
    try testing.expectEqualStrings("r3q", pending.request_id);
    try testing.expectEqual(@as(u64, 600), pending.expires_in_secs);
    const Seen = struct { n: usize = 0 };
    var seen: Seen = .{};
    const answer = try node.wait(testing.allocator, io, pending, &seen, struct {
        fn f(s: *Seen, p: Poll) void {
            _ = p;
            s.n += 1;
        }
    }.f);
    defer answer.deinit(testing.allocator);
    try testing.expectEqualStrings("mesEx6TenMFTtLnTMapXYpBDXpQ1RZ7Z4SA2pAZbnBi", answer.approved);
    try testing.expectEqual(@as(usize, 2), seen.n);

    const req = fake.request(0);
    try testing.expect(std.mem.startsWith(u8, req, "POST /v1/app-grants/request HTTP/1.1\r\nHost: 127.0.0.1:"));
    try testing.expect(std.ascii.findIgnoreCase(req, "\norigin:") == null and std.ascii.findIgnoreCase(req, "sec-fetch-") == null);
    try testing.expect(std.mem.indexOf(u8, req, "Content-Type: application/json\r\n") != null);
    var b58: [64]u8 = undefined;
    const want = try std.fmt.allocPrint(testing.allocator, "{{\"app\":\"{s}\",\"client_name\":\"example-app 1 on a?host\"}}", .{types.encodeBase58(&b58, &app)});
    defer testing.allocator.free(want);
    try testing.expect(std.mem.endsWith(u8, req, want));
    try testing.expect(std.mem.startsWith(u8, fake.request(1), "GET /v1/app-grants/request/r3q HTTP/1.1\r\n"));
}

test "grants: refusals and the other answers" {
    const io = testing.io;
    var addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var fake: FakeGrants = .{ .server = try addr.listen(io, .{}), .answers = &.{
        .{ 403, "{\"error\":\"loopback only\"}" },
        .{ 409, "{\"status\":\"grant_limit\"}" },
        .{ 200, "{\"status\":\"denied\"}" },
        .{ 404, "{\"error\":\"unknown or expired request\"}" },
    } };
    defer fake.server.deinit(io);
    var task = try io.concurrent(FakeGrants.run, .{ &fake, io });
    defer task.cancel(io);
    var node: Node = .{ .port = fake.server.socket.address.getPort(), .timeout = .fromSeconds(5) };
    try testing.expectError(error.Refused, node.request(testing.allocator, io, @splat(1), "x"));
    try testing.expectEqualStrings("403: {\"error\":\"loopback only\"}", node.lastError());
    try testing.expectError(error.GrantLimit, node.request(testing.allocator, io, @splat(1), "x"));
    try testing.expectEqual(Poll.denied, try node.poll(testing.allocator, io, "r"));
    try testing.expectEqual(Poll.gone, try node.poll(testing.allocator, io, "r"));
    try testing.expectError(error.BadAnswer, node.poll(testing.allocator, io, "../x"));
}

test "grants: the token file is private, written whole, refused when others can read it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expect(try loadToken(testing.allocator, io, tmp.dir, "grant") == null);
    try saveToken(io, tmp.dir, "grant", "mesEx6TenMFTtLnTMapXYpBDXpQ1RZ7Z4SA2pAZbnBi");
    try saveToken(io, tmp.dir, "grant", "4Ju9aVeKnvT2Sfbw7cP3"); // replaced whole
    const token = (try loadToken(testing.allocator, io, tmp.dir, "grant")).?;
    defer testing.allocator.free(token);
    try testing.expectEqualStrings("4Ju9aVeKnvT2Sfbw7cP3", token);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "grant.tmp", .{}));
    try testing.expectError(error.BadTokenFile, saveToken(io, tmp.dir, "grant", "not a token"));
    if (@hasDecl(Io.File.Permissions, "toMode")) {
        const st = try tmp.dir.statFile(io, "grant", .{});
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
        const f = try tmp.dir.openFile(io, "grant", .{});
        try f.setPermissions(io, .fromMode(0o644));
        f.close(io);
        try testing.expectError(error.TokenFileNotPrivate, loadToken(testing.allocator, io, tmp.dir, "grant"));
    }
}

test "grants: clientName and isToken" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("a?b", clientName(&buf, "a\x01b"));
    const long: [100]u8 = @splat('x');
    try testing.expectEqual(@as(usize, 64), clientName(&buf, &long).len);
    try testing.expect(isToken("mesEx6TenMFTtLnTMapXYpBDXpQ1RZ7Z4SA2pAZbnBi"));
    try testing.expect(!isToken("0OIl"));
    try testing.expect(!isToken(""));
}
