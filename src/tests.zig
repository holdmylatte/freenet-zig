//! Wire-format tests: inputs and expected outputs are written out byte by
//! byte from the freenet-stdlib type definitions, independently of the
//! library's own encoder. If these pass, the bytes on the wire are right.

const std = @import("std");
const freenet = @import("freenet.zig");
const t = freenet.testing;
const testing = std.testing;

fn le32(comptime v: u32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    return b;
}

fn le64(comptime v: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return b;
}

/// Vec<u8> / String / serde Bytes
fn vec(comptime s: []const u8) [8 + s.len]u8 {
    return le64(s.len) ++ s[0..s.len].*;
}

const web_origin = le32(0) ++ @as([32]u8, @splat(7)); // MessageOrigin::WebApp(id)

/// InboundDelegateMsg::ApplicationMessage { payload, context: [], processed: false }
fn appMsg(comptime payload: []const u8) [4 + 8 + payload.len + 8 + 1]u8 {
    return le32(0) ++ vec(payload) ++ vec("") ++ [_]u8{0};
}

// ---- delegates ---------------------------------------------------------------

const Echo = struct {
    pub fn handle(d: *freenet.Delegate, msg: freenet.Inbound) !void {
        switch (msg) {
            .application => |app| {
                if (std.mem.eql(u8, app.payload, "fail")) return d.fail("nope");
                if (std.mem.eql(u8, app.payload, "boom")) return error.Boom;
                if (std.mem.eql(u8, app.payload, "stale")) {
                    d.failure = "handled"; // as if it had called d.fail(...) and recovered
                    return error.Boom;
                }
                if (std.mem.eql(u8, app.payload, "ctx")) return d.setContext("c1");
                if (std.mem.eql(u8, app.payload, "origin")) return d.replyFmt("{s}", .{@tagName(d.origin)});
                if (std.mem.eql(u8, app.payload, "big")) {
                    // a call's working memory, never freed (a node drops the instance)
                    const big = try d.allocator.alloc(u8, 4 << 20);
                    @memset(big, 7);
                    return d.replyFmt("{d} {}", .{ big[big.len - 1], freenet.abi.native_call != null });
                }
                try d.reply(app.payload);
            },
            .user_response, .contract_state, .unsupported => {},
        }
    }
};

test "delegate: natively each call runs on an arena of its own, freed after; its result outlives it" {
    // 64 calls of 4 MiB each: freed one by one, the replies kept
    var outs: [64][]const u8 = undefined;
    for (&outs) |*o| o.* = t.raw.callDelegate(Echo, "", &web_origin, &appMsg("big"));
    try testing.expect(freenet.abi.native_call == null);
    const expected = le32(0) ++ le64(1) ++ le32(0) ++ vec("7 true") ++ vec("") ++ [_]u8{1};
    for (outs) |o| try testing.expectEqualSlices(u8, &expected, o);
}

test "delegate: reply bytes" {
    const out = t.raw.callDelegate(Echo, "", &web_origin, &appMsg("hi"));
    const expected = le32(0) ++ le64(1) ++ // Ok, one message
        le32(0) ++ vec("hi") ++ vec("") ++ [_]u8{1}; // ApplicationMessage, processed
    try testing.expectEqualSlices(u8, &expected, out);
}

test "delegate: setContext writes the node's context" {
    t.reset();
    const out = t.raw.callDelegate(Echo, "", &web_origin, &appMsg("ctx"));
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(0)), out); // Ok, no messages
    try testing.expectEqualStrings("c1", t.context());
}

test "delegate: errors become DelegateError::Other, malformed input Deser" {
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(1) ++ vec("nope")), t.raw.callDelegate(Echo, "", &web_origin, &appMsg("fail")));
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(1) ++ vec("Boom")), t.raw.callDelegate(Echo, "", &web_origin, &appMsg("boom")));
    // a fail() message the delegate recovered from doesn't stick to a later error
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(1) ++ vec("Boom")), t.raw.callDelegate(Echo, "", &web_origin, &appMsg("stale")));
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(0) ++ vec("EndOfStream")), t.raw.callDelegate(Echo, "", &web_origin, &.{ 0, 0, 0, 0, 0xff }));
}

test "delegate: other inbound variants (e.g. Lifecycle, tag 10) reach handle as .unsupported" {
    const out = t.raw.callDelegate(Echo, "", "", &(le32(10) ++ le32(0)));
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(0)), out);
}

const Guarded = struct {
    pub fn handle(d: *freenet.Delegate, msg: freenet.Inbound) !void {
        switch (msg) {
            .application => {
                try d.requireApp();
                try d.reply("secret");
            },
            .user_response, .contract_state, .unsupported => {},
        }
    }
};

test "delegate: requireApp lets in only the app named by the parameters" {
    t.reset();
    const app: [32]u8 = @splat(7); // the default origin's id
    try testing.expectEqualStrings("secret", (try t.ask(Guarded, "x", .{ .parameters = &app }))[0]);

    const stranger: [32]u8 = @splat(9);
    const refused = try t.send(Guarded, .{ .application = .{ .payload = "x" } }, .{ .parameters = &stranger });
    try testing.expectEqualStrings("this delegate only answers its own web app", refused.err);

    // no parameters: nobody is let in
    const unset = try t.send(Guarded, .{ .application = .{ .payload = "x" } }, .{});
    try testing.expectEqualStrings("this delegate only answers its own web app", unset.err);

    // other delegates and unknown origins are refused too
    const from_delegate = try t.send(Guarded, .{ .application = .{ .payload = "x" } }, .{
        .parameters = &app,
        .origin = .{ .delegate = .{ .key = @splat(7), .code_hash = @splat(7) } },
    });
    try testing.expectEqualStrings("this delegate only answers its own web app", from_delegate.err);
}

test "delegate: origins" {
    t.reset();
    try testing.expectEqualStrings("web_app", (try t.ask(Echo, "origin", .{}))[0]);
    try testing.expectEqualStrings("none", (try t.ask(Echo, "origin", .{ .origin = .none }))[0]);
    try testing.expectEqualStrings("delegate", (try t.ask(Echo, "origin", .{ .origin = .{ .delegate = .{ .key = @splat(1), .code_hash = @splat(2) } } }))[0]);
    // raw MessageOrigin::Delegate(DelegateKey { key, code_hash })
    const delegate_origin = le32(1) ++ @as([64]u8, @splat(3));
    const out = t.raw.callDelegate(Echo, "", &delegate_origin, &appMsg("origin"));
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(1) ++ le32(0) ++ vec("delegate") ++ vec("") ++ [_]u8{1}), out);
}

const Prompter = struct {
    pub fn handle(d: *freenet.Delegate, msg: freenet.Inbound) !void {
        switch (msg) {
            .application => |app| {
                if (std.mem.eql(u8, app.payload, "too many")) {
                    return d.requestUserInput(1, "?", &@as([11][]const u8, @splat("x")));
                }
                if (std.mem.eql(u8, app.payload, "empty label")) return d.requestUserInput(1, "?", &.{""});
                if (std.mem.eql(u8, app.payload, "long label")) return d.requestUserInput(1, "?", &.{&@as([65]u8, @splat('x'))});
                if (std.mem.eql(u8, app.payload, "long message")) return d.requestUserInput(1, &@as([2049]u8, @splat('x')), &.{"ok"});
                try d.reply("asked");
                try d.requestUserInput(0x01020304, "Pay 5?", &.{ "Cancel", "Pay" });
            },
            .user_response => |u| try d.replyFmt("{x}:{s}:{d}", .{ u.request_id, u.response, u.context.len }),
            .contract_state, .unsupported => {},
        }
    }
};

test "delegate: RequestUserInput bytes (after the replies)" {
    t.reset();
    const out = t.raw.callDelegate(Prompter, "", &web_origin, &appMsg("ask"));
    const expected = le32(0) ++ le64(2) ++ // Ok, two messages
        le32(0) ++ vec("asked") ++ vec("") ++ [_]u8{1} ++ // ApplicationMessage, processed
        le32(1) ++ le32(0x01020304) ++ // RequestUserInput { request_id
        vec("Pay 5?") ++ // message: NotificationMessage (serde Bytes)
        le64(2) ++ vec("Cancel") ++ vec("Pay"); // responses: Vec<ClientResponse> }
    try testing.expectEqualSlices(u8, &expected, out);
}

test "delegate: UserResponse (tag 1) reaches handle as .user_response" {
    t.reset();
    // InboundDelegateMsg::UserResponse(UserInputResponse { request_id, response, context })
    const in = le32(1) ++ le32(0xabcdef01) ++ vec("Pay") ++ vec("cx");
    const out = t.raw.callDelegate(Prompter, "", &web_origin, &in);
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(1) ++ le32(0) ++ vec("abcdef01:Pay:2") ++ vec("") ++ [_]u8{1}), out);
    // truncated: a Deser error, not a guess
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(0) ++ vec("EndOfStream")), t.raw.callDelegate(Prompter, "", &web_origin, &(le32(1) ++ [_]u8{ 1, 2 })));
}

test "delegate: testing harness shows prompts and answers them" {
    t.reset();
    try testing.expectEqualStrings("asked", (try t.ask(Prompter, "ask", .{}))[0]);
    const asked = t.prompts();
    try testing.expectEqual(1, asked.len);
    try testing.expectEqual(0x01020304, asked[0].request_id);
    try testing.expectEqualStrings("Pay 5?", asked[0].message);
    try testing.expectEqual(2, asked[0].responses.len);
    try testing.expectEqualStrings("Pay", asked[0].responses[1]);

    const answer = try t.respond(Prompter, asked[0].request_id, "Pay", .{});
    try testing.expectEqualStrings("1020304:Pay:0", answer.ok[0]);
    try testing.expectEqual(0, t.prompts().len);
    const refused = try t.respond(Prompter, 9, "", .{});
    try testing.expectEqualStrings("9::0", refused.ok[0]);
}

test "delegate: requestUserInput refuses what the node would cut" {
    t.reset();
    const cases = [_][2][]const u8{
        .{ "too many", "a prompt needs 1 to 10 responses" },
        .{ "empty label", "prompt responses are 1 to 64 bytes" },
        .{ "long label", "prompt responses are 1 to 64 bytes" },
        .{ "long message", "a prompt message is at most 2048 bytes" },
    };
    for (cases) |c| {
        const res = try t.send(Prompter, .{ .application = .{ .payload = c[0] } }, .{});
        try testing.expectEqualStrings(c[1], res.err);
        try testing.expectEqual(0, t.prompts().len);
    }
}

const Reader = struct {
    pub fn handle(d: *freenet.Delegate, msg: freenet.Inbound) !void {
        switch (msg) {
            .application => |app| {
                if (std.mem.eql(u8, app.payload, "big context")) return d.getContract(@splat(5), &@as([409601]u8, @splat(0)));
                try d.reply("fetching");
                try d.getContract(@splat(5), "n1");
            },
            .contract_state => |c| try d.replyFmt("{x}:{s}:{s}", .{ c.contract_id[0], c.state orelse "none", c.context }),
            .user_response, .unsupported => {},
        }
    }
};

test "delegate: GetContractRequest bytes (last, not processed)" {
    t.reset();
    const out = t.raw.callDelegate(Reader, "", &web_origin, &appMsg("get"));
    const expected = le32(0) ++ le64(2) ++ // Ok, two messages
        le32(0) ++ vec("fetching") ++ vec("") ++ [_]u8{1} ++ // ApplicationMessage, processed
        le32(3) ++ @as([32]u8, @splat(5)) ++ // GetContractRequest { contract_id: 32 bytes
        vec("n1") ++ [_]u8{0}; // context: DelegateContext (Bytes), processed: false }
    try testing.expectEqualSlices(u8, &expected, out);
}

test "delegate: GetContractResponse (tag 2) reaches handle as .contract_state" {
    t.reset();
    // InboundDelegateMsg::GetContractResponse { contract_id, state: Some(WrappedState), context }
    const found = le32(2) ++ @as([32]u8, @splat(0xab)) ++ [_]u8{1} ++ vec("st") ++ vec("n1");
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(1) ++ le32(0) ++ vec("ab:st:n1") ++ vec("") ++ [_]u8{1}), t.raw.callDelegate(Reader, "", &web_origin, &found));
    // state: None (not found, or the node's request failed)
    const missing = le32(2) ++ @as([32]u8, @splat(0xab)) ++ [_]u8{0} ++ vec("n1");
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(1) ++ le32(0) ++ vec("ab:none:n1") ++ vec("") ++ [_]u8{1}), t.raw.callDelegate(Reader, "", &web_origin, &missing));
    // a bad Option tag is a Deser error
    const bad = le32(2) ++ @as([32]u8, @splat(0xab)) ++ [_]u8{2};
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(0) ++ vec("InvalidOption")), t.raw.callDelegate(Reader, "", &web_origin, &bad));
}

test "delegate: testing harness shows contract requests and answers them" {
    t.reset();
    try testing.expectEqualStrings("fetching", (try t.ask(Reader, "get", .{}))[0]);
    const asked = t.contractRequests();
    try testing.expectEqual(1, asked.len);
    try testing.expectEqual(@as([32]u8, @splat(5)), asked[0].contract_id);
    try testing.expectEqualStrings("n1", asked[0].context);
    const got = try t.contractState(Reader, asked[0], "state", .{});
    try testing.expectEqualStrings("5:state:n1", got.ok[0]);
    try testing.expectEqual(0, t.contractRequests().len);
    try testing.expectEqualStrings("5:none:n1", (try t.contractState(Reader, asked[0], null, .{})).ok[0]);
    // a context the node wouldn't take is refused
    const big = try t.send(Reader, .{ .application = .{ .payload = "big context" } }, .{});
    try testing.expectEqualStrings("a contract request's context is at most 400 KiB", big.err);
}

const Subscriber = struct {
    pub fn handle(d: *freenet.Delegate, msg: freenet.Inbound) !void {
        switch (msg) {
            .application => {
                try d.reply("kept");
                try d.getContract(@splat(5), "n1");
                try d.subscribeContract(@splat(7));
                try d.subscribeContract(@splat(8));
            },
            // tag 5: the node's SubscribeContractResponse; tag 6: a ContractNotification
            .unsupported => |u| try d.replyFmt("tag {d}", .{u.tag}),
            .user_response, .contract_state => {},
        }
    }
};

test "delegate: SubscribeContractRequest bytes (after the replies and reads, not processed)" {
    t.reset();
    const out = t.raw.callDelegate(Subscriber, "", &web_origin, &appMsg("keep"));
    const expected = le32(0) ++ le64(4) ++ // Ok, four messages
        le32(0) ++ vec("kept") ++ vec("") ++ [_]u8{1} ++ // ApplicationMessage, processed
        le32(3) ++ @as([32]u8, @splat(5)) ++ vec("n1") ++ [_]u8{0} ++ // GetContractRequest
        le32(6) ++ @as([32]u8, @splat(7)) ++ // SubscribeContractRequest { contract_id: 32 bytes
        vec("") ++ [_]u8{0} ++ // context: DelegateContext (empty), processed: false }
        le32(6) ++ @as([32]u8, @splat(8)) ++ vec("") ++ [_]u8{0};
    try testing.expectEqualSlices(u8, &expected, out);
}

test "delegate: the node's subscribe answer and notifications reach handle as .unsupported" {
    t.reset();
    // InboundDelegateMsg::SubscribeContractResponse (tag 5) and ContractNotification (tag 6):
    // only the tag is read, the rest is `raw`
    const answer = le32(5) ++ @as([32]u8, @splat(7));
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(1) ++ le32(0) ++ vec("tag 5") ++ vec("") ++ [_]u8{1}), t.raw.callDelegate(Subscriber, "", &web_origin, &answer));
    const note = le32(6) ++ @as([32]u8, @splat(7));
    try testing.expectEqualSlices(u8, &(le32(0) ++ le64(1) ++ le32(0) ++ vec("tag 6") ++ vec("") ++ [_]u8{1}), t.raw.callDelegate(Subscriber, "", &web_origin, &note));
}

test "delegate: testing harness shows subscriptions" {
    t.reset();
    try testing.expectEqualStrings("kept", (try t.ask(Subscriber, "keep", .{}))[0]);
    try testing.expectEqual(1, t.contractRequests().len);
    const subs = t.subscriptions();
    try testing.expectEqual(2, subs.len);
    try testing.expectEqual(@as([32]u8, @splat(7)), subs[0]);
    try testing.expectEqual(@as([32]u8, @splat(8)), subs[1]);
    // a failed call clears them
    _ = try t.send(Reader, .{ .application = .{ .payload = "big context" } }, .{});
    try testing.expectEqual(0, t.subscriptions().len);
}

const Vault = struct {
    pub fn handle(d: *freenet.Delegate, msg: freenet.Inbound) !void {
        const app = switch (msg) {
            .application => |a| a,
            .user_response, .contract_state, .unsupported => return,
        };
        const s = d.secrets();
        if (std.mem.startsWith(u8, app.payload, "set ")) {
            try s.set("k", app.payload[4..]);
            try d.reply("ok");
        } else if (std.mem.eql(u8, app.payload, "get")) {
            try d.reply((try s.get("k")) orelse "(none)");
        } else if (std.mem.eql(u8, app.payload, "rm")) {
            try d.reply(if (s.remove("k")) "removed" else "missing");
        } else if (std.mem.eql(u8, app.payload, "list")) {
            try d.replyFmt("{d}", .{(try s.list("")).len});
        }
    }
};

test "delegate: secrets persist across calls" {
    t.reset();
    try testing.expectEqualStrings("(none)", (try t.ask(Vault, "get", .{}))[0]);
    _ = try t.ask(Vault, "set hunter2", .{});
    try testing.expectEqualStrings("hunter2", (try t.ask(Vault, "get", .{}))[0]);
    try testing.expectEqualStrings("hunter2", t.secret("k").?);
    try testing.expectEqualStrings("1", (try t.ask(Vault, "list", .{}))[0]);
    try testing.expectEqualStrings("removed", (try t.ask(Vault, "rm", .{}))[0]);
    try testing.expectEqualStrings("missing", (try t.ask(Vault, "rm", .{}))[0]);
}

// ---- contracts ---------------------------------------------------------------

/// State is a decimal counter; updates are deltas "+N". Needs a related
/// contract when asked to (to exercise request_related / requires).
const Counter = struct {
    pub fn validateState(c: *freenet.Contract, state: []const u8, related: freenet.RelatedContracts) !freenet.ValidateResult {
        if (std.mem.eql(u8, state, "need-related")) {
            if (related.get(@splat(9))) |e| return if (e.state != null) .valid else .invalid;
            return .{ .request_related = try c.allocator.dupe([32]u8, &.{@splat(9)}) };
        }
        _ = std.fmt.parseInt(u64, state, 10) catch return .invalid;
        return .valid;
    }
    pub fn updateState(c: *freenet.Contract, state: []const u8, updates: *freenet.Updates) !freenet.UpdateResult {
        var n = std.fmt.parseInt(u64, state, 10) catch return error.InvalidState;
        while (try updates.next()) |u| switch (u) {
            .delta => |d| {
                if (std.mem.eql(u8, d, "stale")) {
                    c.failure = "handled"; // as if it had called c.fail(...) and recovered
                    return error.InvalidDelta;
                }
                n += std.fmt.parseInt(u64, d[1..], 10) catch return c.fail("bad delta");
            },
            .related_state => return .{ .requires = &.{.{ .id = @splat(9), .mode = .state_then_subscribe }} },
            else => return error.InvalidUpdate,
        };
        return .{ .new_state = try c.allocator.print("{d}", .{n}) };
    }
    pub fn summarizeState(_: *freenet.Contract, state: []const u8) ![]const u8 {
        return state;
    }
    pub fn getStateDelta(_: *freenet.Contract, _: []const u8, _: []const u8) ![]const u8 {
        return error.NotImplemented;
    }
};

test "contract: validate bytes" {
    const no_related = le64(0);
    try testing.expectEqualSlices(u8, &(le32(0) ++ le32(0)), try t.raw.callContract(Counter, .validate_state, "", "41", &no_related));
    try testing.expectEqualSlices(u8, &(le32(0) ++ le32(1)), try t.raw.callContract(Counter, .validate_state, "", "x", &no_related));
    // RequestRelated(vec![id])
    try testing.expectEqualSlices(u8, &(le32(0) ++ le32(2) ++ le64(1) ++ @as([32]u8, @splat(9))), try t.raw.callContract(Counter, .validate_state, "", "need-related", &no_related));
    // with the related state supplied: map { id => Some(state) }
    const related = le64(1) ++ @as([32]u8, @splat(9)) ++ [_]u8{1} ++ vec("s");
    try testing.expectEqualSlices(u8, &(le32(0) ++ le32(0)), try t.raw.callContract(Counter, .validate_state, "", "need-related", &related));
}

test "contract: update bytes" {
    // Vec<UpdateData> [Delta("+2")]
    const updates = le64(1) ++ le32(1) ++ vec("+2");
    // Ok(UpdateModification { new_state: Some("42"), related: [] })
    try testing.expectEqualSlices(u8, &(le32(0) ++ [_]u8{1} ++ vec("42") ++ le64(0)), try t.raw.callContract(Counter, .update_state, "", "40", &updates));
    // RelatedState -> Ok(UpdateModification { new_state: None, related: [{ id, StateThenSubscribe }] })
    const rel = le64(1) ++ le32(3) ++ @as([32]u8, @splat(9)) ++ vec("s");
    try testing.expectEqualSlices(u8, &(le32(0) ++ [_]u8{0} ++ le64(1) ++ @as([32]u8, @splat(9)) ++ le32(1)), try t.raw.callContract(Counter, .update_state, "", "40", &rel));
}

test "contract: error mapping bytes" {
    const bad_delta = le64(1) ++ le32(1) ++ vec("+x");
    // c.fail in update -> InvalidUpdateWithInfo { reason }
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(2) ++ vec("bad delta")), try t.raw.callContract(Counter, .update_state, "", "1", &bad_delta));
    // a recovered c.fail() doesn't override a later error: InvalidDelta
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(4)), try t.raw.callContract(Counter, .update_state, "", "1", &(le64(1) ++ le32(1) ++ vec("stale"))));
    // error.InvalidState -> InvalidState
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(3)), try t.raw.callContract(Counter, .update_state, "", "x", &(le64(0))));
    // error.InvalidUpdate -> InvalidUpdate
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(1)), try t.raw.callContract(Counter, .update_state, "", "1", &(le64(1) ++ le32(0) ++ vec("9"))));
    // truncated input -> Deser("EndOfStream")
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(0) ++ vec("EndOfStream")), try t.raw.callContract(Counter, .update_state, "", "1", &.{ 1, 2 }));
    // any other error -> Other(name)
    try testing.expectEqualSlices(u8, &(le32(1) ++ le32(5) ++ vec("NotImplemented")), try t.raw.callContract(Counter, .state_delta, "", "1", ""));
}

test "contract: summarize bytes and typed helpers" {
    try testing.expectEqualSlices(u8, &(le32(0) ++ vec("7")), try t.raw.callContract(Counter, .summarize_state, "", "7", null));
    const res = try t.update(Counter, "", "1", &.{ .{ .delta = "+1" }, .{ .delta = "+1" } });
    try testing.expectEqualStrings("3", res.ok.new_state);
}

// ---- client (WebSocket API) ----------------------------------------------------
// Requests as freenet.js's Writer calls produce them; responses as the node
// serializes `Result<HostResponse, ClientError>` (client_api/client_events.rs).

const id: [32]u8 = @splat(0x11);
const other_id: [32]u8 = @splat(0x22);
const code_hash: [32]u8 = @splat(0x33);

/// A fake node: the frames it sends (unmasked, binary) and what the client wrote.
const FakeNode = struct {
    input: std.Io.Writer.Allocating,
    in: std.Io.Reader = undefined,
    out: std.Io.Writer.Allocating,

    fn init() FakeNode {
        return .{ .input = .init(testing.allocator), .out = .init(testing.allocator) };
    }

    fn deinit(n: *FakeNode) void {
        n.input.deinit();
        n.out.deinit();
    }

    /// Queues one message, in frames of at most `frame_len` bytes.
    fn send(n: *FakeNode, payload: []const u8, frame_len: usize) !void {
        const w = &n.input.writer;
        var i: usize = 0;
        while (true) {
            const part = payload[i..][0..@min(frame_len, payload.len - i)];
            const fin = i + part.len == payload.len;
            try w.writeByte(@as(u8, if (fin) 0x80 else 0) | @as(u8, if (i == 0) 2 else 0));
            if (part.len < 126) {
                try w.writeByte(@intCast(part.len));
            } else if (part.len <= 0xffff) {
                try w.writeByte(126);
                try w.writeInt(u16, @intCast(part.len), .big);
            } else {
                try w.writeByte(127);
                try w.writeInt(u64, part.len, .big);
            }
            try w.writeAll(part);
            i += part.len;
            if (fin) break;
        }
    }

    fn client(n: *FakeNode) freenet.client.Client {
        n.in = .fixed(n.input.written());
        var c: freenet.client.Client = .init(testing.allocator, testing.io, &n.in, &n.out.writer);
        c.fixed_mask = .{ 0, 0, 0, 0 }; // payloads go out as they are
        return c;
    }
};

const get_request = le32(1) ++ le32(2) ++ id ++ [_]u8{ 0, 0, 0 }; // ContractOp(Get { id, false, false, false })
const ok_contract = le32(0) ++ le32(0); // Ok(HostResponse::ContractResponse(..))
fn getResponse(comptime key_id: [32]u8, comptime state: []const u8) [8 + 4 + 64 + 1 + 8 + state.len]u8 {
    // GetResponse { key: ContractKey { id, code_hash }, contract: None, state }
    return ok_contract ++ le32(0) ++ key_id ++ code_hash ++ [_]u8{0} ++ vec(state);
}
/// Err(ClientError { kind: RequestError(ContractError(<v> ...)) })
const contract_error = le32(1) ++ le32(8) ++ le32(0);

test "client: get request bytes, and the state from a GetResponse" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&getResponse(id, "the state"), 1000);
    var c = n.client();
    const state = (try c.get(testing.allocator, id)).?;
    defer testing.allocator.free(state);
    try testing.expectEqualStrings("the state", state);
    // FIN + binary, masked, 43 bytes; mask 0
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | 43, 0, 0, 0, 0 } ++ get_request), n.out.written());
}

test "client: the client masks its frames" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&getResponse(id, "s"), 1000);
    var c = n.client();
    c.fixed_mask = .{ 0xff, 0, 0xff, 0 };
    const state = (try c.get(testing.allocator, id)).?;
    testing.allocator.free(state);
    var expected = get_request;
    for (&expected, 0..) |*b, i| b.* ^= c.fixed_mask.?[i % 4];
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | 43, 0xff, 0, 0xff, 0 } ++ expected), n.out.written());
}

test "client: get skips other replies, and decodes a contract container" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&(ok_contract ++ le32(5) ++ other_id), 1000); // NotFound for another contract
    try n.send(&(le32(0) ++ le32(3)), 1000); // Ok(HostResponse::Ok)
    // GetResponse with Some(ContractContainer::Wasm(V1(WrappedContract { data, params, key })))
    try n.send(&(ok_contract ++ le32(0) ++ id ++ code_hash ++ [_]u8{1} ++
        le32(0) ++ le32(0) ++ vec("wasm") ++ code_hash ++ vec("params") ++ id ++ code_hash ++ vec("st")), 1000);
    var c = n.client();
    const state = (try c.get(testing.allocator, id)).?;
    defer testing.allocator.free(state);
    try testing.expectEqualStrings("st", state);
}

test "client: the ways a node says it doesn't have the contract" {
    const replies = [_][]const u8{
        &(ok_contract ++ le32(5) ++ id), // ContractResponse::NotFound { instance_id }
        &(contract_error ++ le32(6) ++ id), // MissingContract { key }
        &(contract_error ++ le32(0) ++ id ++ code_hash ++ vec("Contract state Not Found")), // Get { key, cause }
    };
    for (replies) |reply| {
        var n: FakeNode = .init();
        defer n.deinit();
        try n.send(reply, 1000);
        var c = n.client();
        try testing.expect(try c.get(testing.allocator, id) == null);
    }
}

test "client: a zero-length state, and empty_is_missing" {
    for ([_]bool{ false, true }) |missing| {
        var n: FakeNode = .init();
        defer n.deinit();
        try n.send(&getResponse(id, ""), 1000);
        var c = n.client();
        c.empty_is_missing = missing;
        const got = try c.get(testing.allocator, id);
        defer if (got) |st| testing.allocator.free(st);
        if (missing) try testing.expect(got == null) else try testing.expectEqual(@as(usize, 0), got.?.len);
    }
}

test "client: other errors fail the request, and say why" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&(contract_error ++ le32(0) ++ id ++ code_hash ++ vec("timed out")), 1000);
    try n.send(&(contract_error ++ le32(6) ++ other_id), 1000); // MissingContract, not ours
    try n.send(&(le32(1) ++ le32(6) ++ vec("boom")), 1000); // Unhandled { cause }
    var c = n.client();
    var b58: [64]u8 = undefined;
    const id_text = freenet.types.encodeBase58(&b58, &id);
    try testing.expectError(error.NodeError, c.get(testing.allocator, id));
    try testing.expect(std.mem.startsWith(u8, c.lastError(), "Get "));
    try testing.expect(std.mem.endsWith(u8, c.lastError(), ": timed out"));
    try testing.expectEqualStrings(id_text, c.lastError()[4 .. c.lastError().len - 11]);
    try testing.expect(c.lastErrorTransient());
    try testing.expectError(error.NodeError, c.get(testing.allocator, id));
    try testing.expect(std.mem.startsWith(u8, c.lastError(), "MissingContract "));
    try testing.expect(!c.lastErrorTransient());
    try testing.expectError(error.NodeError, c.get(testing.allocator, id));
    try testing.expectEqualStrings("Unhandled: boom", c.lastError());
    try testing.expect(!c.lastErrorTransient());
    try testing.expectError(error.ConnectionClosed, c.get(testing.allocator, id)); // no more input
}

test "client: a network failure is transient, a refusal isn't" {
    var n: FakeNode = .init();
    defer n.deinit();
    const cause = "GET response stream assembly failed for x after exhausting retries: stream assembly: no fragments received within inactivity timeout";
    try n.send(&(le32(1) ++ le32(9) ++ vec(cause)), 1000); // OperationError { cause }
    try n.send(&(le32(1) ++ le32(10)), 1000); // FailedOperation
    try n.send(&(contract_error ++ le32(0) ++ id ++ code_hash ++ vec("invalid state")), 1000); // Get { key, cause }
    try n.send(&(ok_contract ++ le32(5) ++ id), 1000); // NotFound: the connection still works
    var c = n.client();
    try testing.expectError(error.NodeError, c.get(testing.allocator, id));
    try testing.expectEqualStrings("OperationError: " ++ cause, c.lastError());
    try testing.expect(c.lastErrorTransient());
    try testing.expectError(error.NodeError, c.get(testing.allocator, id));
    try testing.expectEqualStrings("FailedOperation", c.lastError());
    try testing.expect(c.lastErrorTransient());
    try testing.expectError(error.NodeError, c.get(testing.allocator, id));
    try testing.expect(!c.lastErrorTransient());
    try testing.expect(try c.get(testing.allocator, id) == null);
}

test "client: a large state in fragments, and a streamed response" {
    const big = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i * 31);
    var res: std.Io.Writer.Allocating = .init(testing.allocator);
    defer res.deinit();
    try res.writer.writeAll(&(ok_contract ++ le32(0) ++ id ++ code_hash ++ [_]u8{0} ++ le64(200_000)));
    try res.writer.writeAll(big);
    const whole = res.written();

    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(whole, 70_000); // fragments with 64-bit lengths, then a 16-bit one
    // StreamHeader { stream_id: 9, total_bytes, content: GetResponse { key, includes_contract: false } }
    try n.send(&(le32(0) ++ le32(5) ++ le32(9) ++ le64(200_085) ++ le32(0) ++ id ++ code_hash ++ [_]u8{0}), 1000);
    // StreamChunk { stream_id, index, total, data } x 3, out of order
    const cuts = [_]usize{ 0, 80_000, 160_000, whole.len };
    for ([_]u32{ 1, 0, 2 }) |i| {
        var chunk: std.Io.Writer.Allocating = .init(testing.allocator);
        defer chunk.deinit();
        const data = whole[cuts[i]..cuts[i + 1]];
        try chunk.writer.writeAll(&(le32(0) ++ le32(4) ++ le32(9)));
        try chunk.writer.writeInt(u32, i, .little);
        try chunk.writer.writeInt(u32, 3, .little);
        try chunk.writer.writeInt(u64, data.len, .little);
        try chunk.writer.writeAll(data);
        try n.send(chunk.written(), 1 << 20);
    }
    var c = n.client();
    for (0..2) |_| {
        const state = (try c.get(testing.allocator, id)).?;
        defer testing.allocator.free(state);
        try testing.expectEqualSlices(u8, big, state);
    }
}

test "client: update sends a Delta and returns the summary" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&(ok_contract ++ le32(3) ++ id ++ code_hash ++ vec("sum")), 1000); // UpdateResponse { key, summary }
    var c = n.client();
    const summary = try c.update(testing.allocator, id, code_hash, "delta!");
    defer testing.allocator.free(summary);
    try testing.expectEqualStrings("sum", summary);
    // ContractOp(Update { key: ContractKey { id, code_hash }, data: UpdateData::Delta(bytes) })
    const request = le32(1) ++ le32(1) ++ id ++ code_hash ++ le32(1) ++ vec("delta!");
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | request.len, 0, 0, 0, 0 } ++ request), n.out.written());

    var n2: FakeNode = .init();
    defer n2.deinit();
    try n2.send(&(contract_error ++ le32(2) ++ id ++ code_hash ++ vec("invalid delta")), 1000);
    var c2 = n2.client();
    try testing.expectError(error.NodeError, c2.update(testing.allocator, id, code_hash, "x"));
    try testing.expect(std.mem.endsWith(u8, c2.lastError(), ": invalid delta"));
}

test "client: put sends the code, params and state; a PutResponse or an UpdateResponse counts" {
    const wasm = "\x00asm-code";
    const params = "pp";
    const put_id = freenet.types.contractInstanceId(wasm, params);
    const put_hash = freenet.types.codeHash(wasm);
    // ContractOp(Put { contract: Wasm(V1(WrappedContract { data: ContractCode { data, code_hash }, params, key })),
    //   state, related_contracts: empty, subscribe: false, blocking_subscribe: false }), as freenet.js `put`
    const request = le32(1) ++ le32(0) ++ le32(0) ++ le32(0) ++ vec(wasm) ++ put_hash ++ vec(params) ++ put_id ++ put_hash ++ vec("state") ++ [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 0, 0 };
    for ([_][]const u8{ &(ok_contract ++ le32(1) ++ put_id ++ put_hash), &(ok_contract ++ le32(3) ++ put_id ++ put_hash ++ vec("sum")) }) |reply| {
        var n: FakeNode = .init();
        defer n.deinit();
        try n.send(reply, 1000);
        var c = n.client();
        try c.put(testing.allocator, wasm, params, "state");
        // over 125 bytes: the 16-bit extended length
        try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | 126, 0, request.len, 0, 0, 0, 0 } ++ request), n.out.written());
    }
    var n2: FakeNode = .init();
    defer n2.deinit();
    try n2.send(&(contract_error ++ le32(1) ++ put_id ++ put_hash ++ vec("invalid state")), 1000);
    var c2 = n2.client();
    try testing.expectError(error.NodeError, c2.put(testing.allocator, wasm, params, "x"));
    try testing.expect(std.mem.endsWith(u8, c2.lastError(), ": invalid state"));
}

test "client: putWith subscribe sets the subscribe byte, as freenet.js put(state, { subscribe: true })" {
    const wasm = "\x00asm-code";
    const params = "pp";
    const put_id = freenet.types.contractInstanceId(wasm, params);
    const put_hash = freenet.types.codeHash(wasm);
    // the same Put, with subscribe: true, blocking_subscribe: false
    const request = le32(1) ++ le32(0) ++ le32(0) ++ le32(0) ++ vec(wasm) ++ put_hash ++ vec(params) ++ put_id ++ put_hash ++ vec("state") ++ [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 1, 0 };
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&(ok_contract ++ le32(1) ++ put_id ++ put_hash), 1000);
    var c = n.client();
    try c.putWith(testing.allocator, wasm, params, "state", .{ .subscribe = true });
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | 126, 0, request.len, 0, 0, 0, 0 } ++ request), n.out.written());
}

const dkey: freenet.types.DelegateKey = .{ .key = @splat(0x44), .code_hash = @splat(0x55) };
const ok_delegate = le32(0) ++ le32(1) ++ dkey.key ++ dkey.code_hash; // Ok(HostResponse::DelegateResponse { key, values })

test "client: a message to a delegate, its replies and the prompts the node didn't show" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&(le32(0) ++ le32(3)), 1000); // Ok(HostResponse::Ok): not this request's answer
    try n.send(&(le32(0) ++ le32(1) ++ @as([32]u8, @splat(0x66)) ++ dkey.code_hash ++ le64(0)), 1000); // another delegate's
    // two replies and a RequestUserInput { request_id: 7, message, responses: ["Cancel", "Pay"] }
    try n.send(&(ok_delegate ++ le64(3) ++ appMsg("one") ++ appMsg("two") ++
        le32(1) ++ le32(7) ++ vec("Pay 5?") ++ le64(2) ++ vec("Cancel") ++ vec("Pay")), 1000);
    var c = n.client();
    const reply = try c.sendToDelegate(testing.allocator, dkey, "pp", "hello");
    defer reply.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), reply.payloads.len);
    try testing.expectEqualStrings("one", reply.payloads[0]);
    try testing.expectEqualStrings("two", reply.payloads[1]);
    try testing.expectEqual(@as(usize, 1), reply.prompts.len);
    try testing.expectEqual(@as(u32, 7), reply.prompts[0].request_id);
    try testing.expectEqualStrings("Pay 5?", reply.prompts[0].message);
    try testing.expectEqualStrings("Pay", reply.prompts[0].labels[1]);
    // DelegateOp(ApplicationMessages { key: DelegateKey { key, code_hash }, params, inbound: [ApplicationMessage] }), as freenet.js
    const request = le32(0) ++ le32(0) ++ dkey.key ++ dkey.code_hash ++ vec("pp") ++ le64(1) ++ appMsg("hello");
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | request.len, 0, 0, 0, 0 } ++ request), n.out.written());
}

test "client: an answer to a delegate's prompt" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&(ok_delegate ++ le64(1) ++ appMsg("paid")), 1000);
    var c = n.client();
    const reply = try c.respondToDelegate(testing.allocator, dkey, "", 7, "Pay");
    defer reply.deinit(testing.allocator);
    try testing.expectEqualStrings("paid", reply.payloads[0]);
    // inbound: UserResponse(UserInputResponse { request_id, response, context })
    const request = le32(0) ++ le32(0) ++ dkey.key ++ dkey.code_hash ++ vec("") ++ le64(1) ++ le32(1) ++ le32(7) ++ vec("Pay") ++ vec("");
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | request.len, 0, 0, 0, 0 } ++ request), n.out.written());
}

test "client: a delegate's failure says why" {
    var n: FakeNode = .init();
    defer n.deinit();
    // Err(RequestError(DelegateError(ExecutionError(cause))))
    try n.send(&(le32(1) ++ le32(8) ++ le32(1) ++ le32(1) ++ vec("this delegate only answers its own web app")), 1000);
    // Err(RequestError(DelegateError(Missing(key))))
    try n.send(&(le32(1) ++ le32(8) ++ le32(1) ++ le32(2) ++ dkey.key ++ dkey.code_hash), 1000);
    var c = n.client();
    try testing.expectError(error.NodeError, c.sendToDelegate(testing.allocator, dkey, "", "whoami"));
    try testing.expectEqualStrings("DelegateExecutionError: this delegate only answers its own web app", c.lastError());
    try testing.expectError(error.NodeError, c.sendToDelegate(testing.allocator, dkey, "", "whoami"));
    try testing.expect(std.mem.startsWith(u8, c.lastError(), "MissingDelegate "));
}

test "client: registering a delegate sends its code and key; Ok counts" {
    const wasm = "\x00asm-delegate";
    const params = "app";
    const k = freenet.types.delegateKey(wasm, params);
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&(le32(0) ++ le32(3)), 1000); // Ok(HostResponse::Ok)
    var c = n.client();
    try c.registerDelegate(testing.allocator, wasm, params);
    // DelegateOp(RegisterDelegate { delegate: Wasm(V1(Delegate { parameters, data: { data, code_hash }, key })), cipher, nonce })
    const request = le32(0) ++ le32(1) ++ le32(0) ++ le32(0) ++ vec(params) ++ vec(wasm) ++ k.code_hash ++ k.key ++ k.code_hash ++ @as([56]u8, @splat(0));
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | 126, 0, request.len, 0, 0, 0, 0 } ++ request), n.out.written());
}

// ---- subscriptions, app grants, the delegate backoff ----

/// Ok(ContractResponse::UpdateNotification { key, update: UpdateData }).
fn notificationOf(comptime key_id: [32]u8, comptime update: anytype) [8 + 4 + 64 + update.len]u8 {
    return ok_contract ++ le32(2) ++ key_id ++ code_hash ++ update;
}
/// Ok(ContractResponse::SubscribeResponse { key, subscribed }).
fn subscribeResponse(comptime key_id: [32]u8, comptime subscribed: bool) [8 + 4 + 64 + 1]u8 {
    return ok_contract ++ le32(4) ++ key_id ++ code_hash ++ [_]u8{@intFromBool(subscribed)};
}

test "client: Subscribe request bytes, with a summary and without" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&subscribeResponse(other_id, true), 1000); // another contract's answer: skipped
    try n.send(&subscribeResponse(id, true), 1000);
    try n.send(&subscribeResponse(id, false), 1000);
    var c = n.client();
    defer c.close();
    try testing.expect(try c.subscribe(testing.allocator, id, "sum"));
    try testing.expect(!try c.subscribe(testing.allocator, id, null));
    // ContractOp(Subscribe { key: ContractInstanceId, summary: Some(StateSummary) }), then summary: None
    const with = le32(1) ++ le32(3) ++ id ++ [_]u8{1} ++ vec("sum");
    const without = le32(1) ++ le32(3) ++ id ++ [_]u8{0};
    const written = n.out.written();
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | with.len, 0, 0, 0, 0 } ++ with), written[0 .. 6 + with.len]);
    try testing.expectEqualSlices(u8, &([_]u8{ 0x82, 0x80 | without.len, 0, 0, 0, 0 } ++ without), written[6 + with.len ..][0 .. 6 + without.len]);
}

test "client: pushes are kept while another request waits, all six UpdateData kinds" {
    const rel: [32]u8 = @splat(0x77);
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&notificationOf(id, le32(0) ++ vec("whole")), 1000); // State
    try n.send(&notificationOf(id, le32(1) ++ vec("d")), 1000); // Delta
    try n.send(&subscribeResponse(id, true), 1000);
    try n.send(&notificationOf(other_id, le32(2) ++ vec("s") ++ vec("dd")), 1000); // StateAndDelta
    try n.send(&getResponse(id, "st"), 1000);
    try n.send(&notificationOf(id, le32(3) ++ rel ++ vec("rs")), 1000); // RelatedState
    try n.send(&notificationOf(id, le32(4) ++ rel ++ vec("rd")), 1000); // RelatedDelta
    try n.send(&notificationOf(id, le32(5) ++ rel ++ vec("rss") ++ vec("rdd")), 1000); // RelatedStateAndDelta
    var c = n.client();
    defer c.close();
    try testing.expect(try c.subscribe(testing.allocator, id, null));
    const st = (try c.get(testing.allocator, id)).?;
    defer testing.allocator.free(st);
    try testing.expectEqualStrings("st", st);
    try testing.expectEqual(@as(usize, 3), c.notifications.items.len);

    const a = (try c.nextNotification(null)).?;
    defer a.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &id, &a.key.id);
    try testing.expectEqualSlices(u8, &code_hash, &a.key.code_hash);
    try testing.expectEqualStrings("whole", a.update.state);
    const b = (try c.nextNotification(null)).?;
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("d", b.update.delta);
    const sd = (try c.nextNotification(null)).?;
    defer sd.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &other_id, &sd.key.id);
    try testing.expectEqualStrings("s", sd.update.state_and_delta.state);
    try testing.expectEqualStrings("dd", sd.update.state_and_delta.delta);
    // the rest arrive after: read from the connection
    const r1 = (try c.nextNotification(null)).?;
    defer r1.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &rel, &r1.update.related_state.related_to);
    try testing.expectEqualStrings("rs", r1.update.related_state.state);
    const r2 = (try c.nextNotification(null)).?;
    defer r2.deinit(testing.allocator);
    try testing.expectEqualStrings("rd", r2.update.related_delta.delta);
    const r3 = (try c.nextNotification(null)).?;
    defer r3.deinit(testing.allocator);
    try testing.expectEqualStrings("rss", r3.update.related_state_and_delta.state);
    try testing.expectEqualStrings("rdd", r3.update.related_state_and_delta.delta);
    try testing.expectError(error.ConnectionClosed, c.nextNotification(null)); // no more input
}

test "client: an unknown UpdateData kind is a bad response; a refused Subscribe says why" {
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&notificationOf(id, le32(6)), 1000);
    var c = n.client();
    defer c.close();
    try testing.expectError(error.BadResponse, c.nextNotification(null));

    var m: FakeNode = .init();
    defer m.deinit();
    try m.send(&(contract_error ++ le32(3) ++ other_id ++ code_hash ++ vec("not ours")), 1000); // another contract's refusal
    try m.send(&(contract_error ++ le32(3) ++ id ++ code_hash ++ vec("PUT the contract or GET the contract first")), 1000);
    var d = m.client();
    defer d.close();
    try testing.expectError(error.NodeError, d.subscribe(testing.allocator, id, null));
    try testing.expect(std.mem.endsWith(u8, d.lastError(), "GET the contract first"));
    try testing.expect(d.lastErrorNotCached());

    // freenet 0.2.173: a keyless OperationError (seen on a real node)
    var o: FakeNode = .init();
    defer o.deinit();
    try o.send(&(le32(1) ++ le32(9) ++ vec("Node error: Cannot subscribe to contract X: contract WASM/parameters not cached locally. PUT the contract or GET the contract before subscribing.")), 1000);
    var e = o.client();
    defer e.close();
    try testing.expectError(error.NodeError, e.subscribe(testing.allocator, id, null));
    try testing.expect(e.lastErrorNotCached());
}

test "client: the node's delegate backoff is DelegateRateLimited, with the wait" {
    var n: FakeNode = .init();
    defer n.deinit();
    const backoff = "delegate HUhpFirNqHoHQfeNbfqZYeQyt4totwh5YFLGZm3WsjRe is rate limited after repeated failures; retry in 113 ms";
    // Err(RequestError(DelegateError(ExecutionError(cause)))), as freenet 0.2.173 sends it
    try n.send(&(le32(1) ++ le32(8) ++ le32(1) ++ le32(1) ++ vec(backoff)), 1000);
    try n.send(&(le32(1) ++ le32(8) ++ le32(1) ++ le32(1) ++ vec("delegate x is rate limited after repeated failures; retry in soon")), 1000);
    try n.send(&(le32(1) ++ le32(8) ++ le32(1) ++ le32(1) ++ vec(backoff)), 1000);
    try n.send(&(ok_delegate ++ le64(1) ++ appMsg("ok")), 1000);
    var c = n.client();
    defer c.close();
    try testing.expectError(error.DelegateRateLimited, c.sendToDelegate(testing.allocator, dkey, "", "status"));
    try testing.expectEqual(@as(i96, 113 * std.time.ns_per_ms), c.retryAfter().?.nanoseconds);
    try testing.expect(c.lastErrorTransient());
    // a delegate's own text that only looks like it is its failure
    try testing.expectError(error.NodeError, c.sendToDelegate(testing.allocator, dkey, "", "status"));
    try testing.expect(c.retryAfter() == null);
    try testing.expectError(error.DelegateRateLimited, c.registerDelegate(testing.allocator, "\x00asm", ""));
    const reply = try c.sendToDelegate(testing.allocator, dkey, "", "status");
    defer reply.deinit(testing.allocator);
    try testing.expectEqualStrings("ok", reply.payloads[0]);
}

/// A close frame from the node (unmasked) with a code and a reason.
fn closeFrame(comptime code: u16, comptime reason: []const u8) [4 + reason.len]u8 {
    return [_]u8{ 0x88, 2 + reason.len } ++ [_]u8{ code >> 8, code & 0xff } ++ reason[0..reason.len].*;
}
/// Err(ClientError { kind: Unhandled { cause } }).
fn unhandled(comptime cause: []const u8) [8 + 8 + cause.len]u8 {
    return le32(1) ++ le32(6) ++ vec(cause);
}

test "client: a token connection's auth close is the grant error, its message no answer" {
    const cases = .{
        .{ 4401, "AUTH_TOKEN_INVALID", error.GrantInvalid },
        .{ 4403, "AUTH_TOKEN_NOT_USABLE_HERE", error.GrantNotUsableHere },
        .{ 4503, "AUTH_TOKEN_UNAVAILABLE", error.GrantUnavailable },
    };
    inline for (cases) |case| {
        var n: FakeNode = .init();
        defer n.deinit();
        try n.send(&unhandled(case[1] ++ ": explained"), 1000);
        try n.input.writer.writeAll(&closeFrame(case[0], case[1]));
        var c = n.client();
        defer c.close();
        c.granted = true;
        try testing.expectError(case[2], c.sendToDelegate(testing.allocator, dkey, "", "key"));
        try testing.expectEqual(@as(?u16, case[0]), c.closeCode());
        try testing.expectEqualStrings(case[1], c.closeReason());
        try testing.expectEqualStrings("Unhandled: " ++ case[1] ++ ": explained", c.lastError());
    }
    // without a token, the same bytes are an error that answers, and a plain close
    var n: FakeNode = .init();
    defer n.deinit();
    try n.send(&unhandled("AUTH_TOKEN_INVALID: explained"), 1000);
    try n.input.writer.writeAll(&closeFrame(4401, "AUTH_TOKEN_INVALID"));
    var c = n.client();
    defer c.close();
    try testing.expectError(error.NodeError, c.sendToDelegate(testing.allocator, dkey, "", "key"));
    try testing.expectError(error.ConnectionClosed, c.sendToDelegate(testing.allocator, dkey, "", "key"));
    try testing.expectEqual(@as(?u16, 4401), c.closeCode());
}
