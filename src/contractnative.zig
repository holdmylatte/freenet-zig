//! A contract's four functions called natively, as a native program beside a
//! node runs them (`freenet.contract.native`): to merge a followed copy of a
//! contract's state the way the node does, without a Wasm runtime.
//!
//! `Native(Impl)` calls `Impl`'s functions directly with the caller's
//! allocator (give it an arena and free it when done with the results: the
//! contract's own allocations go there too), and maps errors exactly as the
//! Wasm entry points (`contract.Exports`) encode them for the node:
//! `c.fail(reason)` is `invalid_update_with_info` in `update` and `other`
//! elsewhere, `error.InvalidUpdate`/`InvalidState`/`InvalidDelta` the
//! same-named kinds, malformed input `deser`, any other error `other` (its
//! name). The one difference: running out of memory is `error.OutOfMemory`
//! here (the Wasm entry points report it to the node as `other`).
//!
//! Merging natively is the Wasm's merge only when both are built from the same
//! source: an app that follows its own contracts tests the two against each
//! other.
//!
//! ```zig
//! const Account = freenet.contract.native.Native(@import("account.zig"));
//! var arena: std.heap.ArenaAllocator = .init(gpa);
//! defer arena.deinit();
//! switch (try Account.update(arena.allocator(), params, state, &.{.{ .delta = delta }})) {
//!     .ok => |r| ..., // r.new_state, or r.requires
//!     .err => |e| ...,
//! }
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const bincode = @import("bincode.zig");
const contract = @import("contract.zig");

/// A `ContractError` as the node would receive it.
pub const ContractError = union(enum) {
    deser: []const u8,
    invalid_update,
    invalid_update_with_info: []const u8,
    invalid_state,
    invalid_delta,
    other: []const u8,
};

pub fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, err: ContractError };
}

pub fn Native(comptime Impl: type) type {
    inline for (.{ "validateState", "updateState", "summarizeState", "getStateDelta" }) |name| {
        if (!@hasDecl(Impl, name)) @compileError("contract " ++ @typeName(Impl) ++ " must declare `pub fn " ++ name ++ "`");
    }
    return struct {
        pub fn validate(gpa: Allocator, parameters: []const u8, state: []const u8, related: contract.RelatedContracts) Allocator.Error!Outcome(contract.ValidateResult) {
            var c: contract.Contract = .{ .allocator = gpa, .parameters = parameters };
            const res = Impl.validateState(&c, state, related) catch |err| return .{ .err = try errorOf(&c, err, false) };
            return .{ .ok = res };
        }

        /// The updates as the node passes them (`Vec<UpdateData>`, encoded and
        /// read back through `contract.Updates`, as the Wasm reads them).
        pub fn update(gpa: Allocator, parameters: []const u8, state: []const u8, updates: []const contract.Update) Allocator.Error!Outcome(contract.UpdateResult) {
            var w: bincode.Writer = .init(gpa);
            try encodeUpdates(&w, updates);
            var c: contract.Contract = .{ .allocator = gpa, .parameters = parameters };
            var data = contract.Updates.init(w.items()) catch |err| return .{ .err = try errorOf(&c, err, true) };
            const res = Impl.updateState(&c, state, &data) catch |err| return .{ .err = try errorOf(&c, err, true) };
            switch (res) {
                .requires => |reqs| if (reqs.len == 0) return .{ .err = try errorOf(&c, error.EmptyRequires, true) },
                .new_state => {},
            }
            return .{ .ok = res };
        }

        pub fn summarize(gpa: Allocator, parameters: []const u8, state: []const u8) Allocator.Error!Outcome([]const u8) {
            var c: contract.Contract = .{ .allocator = gpa, .parameters = parameters };
            const res = Impl.summarizeState(&c, state) catch |err| return .{ .err = try errorOf(&c, err, false) };
            return .{ .ok = res };
        }

        pub fn delta(gpa: Allocator, parameters: []const u8, state: []const u8, summary: []const u8) Allocator.Error!Outcome([]const u8) {
            var c: contract.Contract = .{ .allocator = gpa, .parameters = parameters };
            const res = Impl.getStateDelta(&c, state, summary) catch |err| return .{ .err = try errorOf(&c, err, false) };
            return .{ .ok = res };
        }
    };
}

/// `contract.zig`'s `encodeErrorInner`, as a value (keep the two the same).
fn errorOf(c: *const contract.Contract, err: anyerror, in_update: bool) Allocator.Error!ContractError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.ContractFailed) {
        const reason = c.failure orelse "ContractFailed";
        return if (in_update) .{ .invalid_update_with_info = reason } else .{ .other = reason };
    }
    return switch (err) {
        error.InvalidUpdate => .invalid_update,
        error.InvalidState => .invalid_state,
        error.InvalidDelta => .invalid_delta,
        error.EndOfStream, error.InvalidBool, error.InvalidOption, error.UnknownUpdateKind => .{ .deser = @errorName(err) },
        else => .{ .other = @errorName(err) },
    };
}

/// `Vec<UpdateData>`, as the node encodes an update's data.
pub fn encodeUpdates(w: *bincode.Writer, updates: []const contract.Update) Allocator.Error!void {
    try w.int(u64, updates.len);
    for (updates) |u| switch (u) {
        .state => |s| {
            try w.tag(0);
            try w.bytes(s);
        },
        .delta => |d| {
            try w.tag(1);
            try w.bytes(d);
        },
        .state_and_delta => |x| {
            try w.tag(2);
            try w.bytes(x.state);
            try w.bytes(x.delta);
        },
        .related_state => |x| {
            try w.tag(3);
            try w.raw(&x.related_to);
            try w.bytes(x.state);
        },
        .related_delta => |x| {
            try w.tag(4);
            try w.raw(&x.related_to);
            try w.bytes(x.delta);
        },
        .related_state_and_delta => |x| {
            try w.tag(5);
            try w.raw(&x.related_to);
            try w.bytes(x.state);
            try w.bytes(x.delta);
        },
    };
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;
const ftesting = @import("testing.zig");

/// Every outcome the mapping knows, chosen by the state's first byte.
const Probe = struct {
    pub fn validateState(c: *contract.Contract, state: []const u8, related: contract.RelatedContracts) !contract.ValidateResult {
        if (state.len == 0) return .valid;
        return switch (state[0]) {
            'i' => .invalid,
            'r' => .{ .request_related = &.{@as([32]u8, @splat(9))} },
            'n' => if (related.get(@splat(9)) != null) .valid else .invalid,
            else => try fails(c, state[0]),
        };
    }
    pub fn updateState(c: *contract.Contract, state: []const u8, updates: *contract.Updates) !contract.UpdateResult {
        if (state.len > 0) switch (state[0]) {
            'q' => return .{ .requires = &.{.{ .id = @splat(3), .mode = .state_then_subscribe }} },
            'e' => return .{ .requires = &.{} },
            else => _ = try fails(c, state[0]),
        };
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(c.allocator, state);
        while (try updates.next()) |u| switch (u) {
            .delta => |d| try out.appendSlice(c.allocator, d),
            .state => |s| try out.appendSlice(c.allocator, s),
            else => return error.InvalidUpdate,
        };
        return .{ .new_state = out.items };
    }
    pub fn summarizeState(c: *contract.Contract, state: []const u8) ![]const u8 {
        if (state.len > 0) _ = try fails(c, state[0]);
        return std.fmt.allocPrint(c.allocator, "{d}", .{state.len});
    }
    pub fn getStateDelta(c: *contract.Contract, state: []const u8, summary: []const u8) ![]const u8 {
        if (state.len > 0) _ = try fails(c, state[0]);
        return std.mem.concat(c.allocator, u8, &.{ state, "|", summary });
    }
    fn fails(c: *contract.Contract, kind: u8) !contract.ValidateResult {
        return switch (kind) {
            'f' => c.fail("refused by the probe"),
            'u' => error.InvalidUpdate,
            's' => error.InvalidState,
            'd' => error.InvalidDelta,
            'o' => error.EndOfStream,
            'x' => error.SomethingElse,
            else => .valid,
        };
    }
};

fn expectSameError(want: ContractError, got: ContractError) !void {
    try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    switch (want) {
        .deser, .invalid_update_with_info, .other => |w| try testing.expectEqualStrings(w, switch (got) {
            .deser, .invalid_update_with_info, .other => |g| g,
            else => unreachable,
        }),
        else => {},
    }
}

fn expectSameBytes(want: Outcome([]const u8), got: Outcome([]const u8)) !void {
    switch (want) {
        .ok => |w| try testing.expectEqualStrings(w, got.ok),
        .err => |w| try expectSameError(w, got.err),
    }
}

test "native calls give what the Wasm entry points give the node, for every outcome" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const N = Native(Probe);
    const P = "params";
    for ([_][]const u8{ "", "f", "u", "s", "d", "o", "x", "ok" }) |state| {
        try expectSameBytes(try ftesting.summarize(Probe, P, state), try N.summarize(a, P, state));
        try expectSameBytes(try ftesting.delta(Probe, P, state, "sum"), try N.delta(a, P, state, "sum"));
    }
    for ([_][]const u8{ "", "i", "r", "n", "f", "u", "s", "d", "o", "x" }) |state| {
        for ([_]contract.RelatedContracts{ .{}, .{ .entries = &.{.{ .id = @splat(9), .state = "s" }} } }) |related| {
            const want = try ftesting.validate(Probe, P, state, related);
            const got = try N.validate(a, P, state, related);
            switch (want) {
                .ok => |w| switch (w) {
                    .valid, .invalid => try testing.expectEqual(std.meta.activeTag(w), std.meta.activeTag(got.ok)),
                    .request_related => |ids| try testing.expectEqualSlices([32]u8, ids, got.ok.request_related),
                },
                .err => |w| try expectSameError(w, got.err),
            }
        }
    }
    const updates = [_]contract.Update{ .{ .delta = "+d" }, .{ .state = "+s" } };
    for ([_][]const u8{ "", "base", "q", "e", "f", "u", "s", "d", "o", "x" }) |state| {
        for ([_][]const contract.Update{ &.{}, &updates, &.{.{ .related_state = .{ .related_to = @splat(1), .state = "r" } }} }) |ups| {
            const want = try ftesting.update(Probe, P, state, ups);
            const got = try N.update(a, P, state, ups);
            switch (want) {
                .ok => |w| switch (w) {
                    .new_state => |s| try testing.expectEqualStrings(s, got.ok.new_state),
                    .requires => |r| {
                        try testing.expectEqual(r.len, got.ok.requires.len);
                        for (r, got.ok.requires) |x, y| {
                            try testing.expectEqualSlices(u8, &x.id, &y.id);
                            try testing.expectEqual(x.mode, y.mode);
                        }
                    },
                },
                .err => |w| try expectSameError(w, got.err),
            }
        }
    }
    // a `c.fail` is `invalid_update_with_info` in update, `other` elsewhere; EmptyRequires is other
    try testing.expectEqualStrings("refused by the probe", (try N.update(a, P, "f", &.{})).err.invalid_update_with_info);
    try testing.expectEqualStrings("refused by the probe", (try N.summarize(a, P, "f")).err.other);
    try testing.expectEqualStrings("EmptyRequires", (try N.update(a, P, "e", &.{})).err.other);
    try testing.expectEqualStrings("EndOfStream", (try N.delta(a, P, "o", "")).err.deser);
}
