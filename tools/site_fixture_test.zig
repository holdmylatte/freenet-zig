//! The site reader (src/sitereader.zig) on a site freenet-pack built in this
//! build (build.zig: a fixed key and release, js/test_contract.zig embedded as
//! a delegate and as a contract), so a change to freenet-pack's layout that the
//! reader doesn't follow fails here.

const std = @import("std");
const freenet = @import("freenet");
const fixture = @import("fixture");
const testing = std.testing;

test "the site reader reads back what freenet-pack packed" {
    const public_key: [32]u8 = fixture.params[0..32].*;
    var site = try freenet.sitereader.parse(testing.allocator, fixture.state, .{ .public_key = public_key });
    defer site.deinit();

    try testing.expectEqual(@as(u32, 1_780_000_000), site.version);
    // freenet-pack versions the references to packed files
    try testing.expectEqualStrings("<script src=\"freenet.js?v=1780000000\"></script>\n", site.file("index.html").?);
    try testing.expectEqualStrings("const extra = [];\n", site.file("js/extra.js").?);
    try testing.expect(site.file("freenet.js") != null);

    const app_id = freenet.types.contractInstanceId(fixture.web_container, &public_key);
    try testing.expectEqualSlices(u8, &app_id, &site.app_id.?);

    try testing.expectEqual(@as(usize, 1), site.delegates.len);
    const d = site.delegate("lines-delegate").?;
    try testing.expectEqualSlices(u8, fixture.lines, d.wasm);
    try testing.expectEqualSlices(u8, &app_id, d.parameters);
    try testing.expectEqualSlices(u8, &freenet.types.delegateKey(fixture.lines, &app_id).key, &d.key);

    try testing.expectEqual(@as(usize, 1), site.contracts.len);
    const c = site.contractByHash(freenet.types.codeHash(fixture.lines)).?;
    try testing.expectEqualStrings("lines", c.name);
    try testing.expectEqualSlices(u8, fixture.lines, c.wasm);

    // the same state checked against another key is refused
    try testing.expectError(error.BadSignature, freenet.sitereader.parse(testing.allocator, fixture.state, .{ .public_key = @splat(1) }));
}
