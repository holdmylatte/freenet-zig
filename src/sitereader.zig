//! Reading a signed site back: the state the built-in web container stores
//! (`webapp.zig`'s layout, as `freenet-pack` writes it and `fdev website`
//! does), its files by name, and the table `freenet-pack` embeds in the
//! packed `freenet.js`: each delegate's and contract's name, Wasm, code hash
//! (and a delegate's key and parameters), and the app's id.
//!
//! For a native program that takes its release from its own app's site (a
//! daemon reads the code hashes and the embedded Wasm of the release it
//! serves): the node already checked the state's signature when it was put,
//! so `read` only checks that it decodes, unless given the publisher's key.
//!
//! ```zig
//! var c = try freenet.client.Client.connect(gpa, io, "127.0.0.1", 7509);
//! defer c.close();
//! var site = try freenet.sitereader.read(gpa, &c, site_id, .{});
//! defer site.deinit();
//! const page = site.file("index.html").?;
//! const worker = site.delegate("worker").?; // .wasm, .key, .code_hash, .parameters
//! ```
//!
//! Everything a `Site` holds lives in its own arena; `deinit` frees it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const webapp = @import("webapp.zig");

pub const Error = error{
    /// The state isn't a web container's (layout, metadata, version 0).
    InvalidState,
    /// `Options.public_key` was given and the signature isn't by it.
    BadSignature,
    /// The archive isn't a .xz stream of a tar archive.
    BadArchive,
    /// The archive unpacks to more than `Options.max_unpacked` bytes.
    ArchiveTooLarge,
    /// Two files of the archive have the same name.
    DuplicateFile,
    /// `freenet.js` holds an embedded table this reader can't parse, or one
    /// whose code hashes or keys don't match its Wasm.
    BadEmbeddedTable,
} || Allocator.Error;

/// A delegate `freenet-pack` embedded (`--delegate <name>=<wasm>`).
pub const Delegate = struct {
    name: []const u8,
    wasm: []const u8,
    /// The delegate's key: BLAKE3(code hash ‖ parameters).
    key: [32]u8,
    code_hash: types.CodeHash,
    /// Its parameters: the app's id, as freenet-pack sets them.
    parameters: []const u8,
};

/// A contract `freenet-pack` embedded (`--embed-contract <name>=<wasm>`).
pub const Contract = struct {
    name: []const u8,
    wasm: []const u8,
    code_hash: types.CodeHash,
};

pub const Site = struct {
    arena: std.heap.ArenaAllocator,
    /// The release number (the signed metadata's version).
    version: u32,
    /// The archive's regular files, in archive order.
    files: []const webapp.File,
    /// From the packed `freenet.js` (empty when the site has none, as an
    /// archive signed with `--archive` doesn't).
    delegates: []const Delegate,
    contracts: []const Contract,
    /// `FreenetClient.appId`, when the site has a packed `freenet.js`.
    app_id: ?[32]u8,

    pub fn deinit(s: *Site) void {
        s.arena.deinit();
        s.* = undefined;
    }

    pub fn file(s: *const Site, name: []const u8) ?[]const u8 {
        for (s.files) |f| if (std.mem.eql(u8, f.name, name)) return f.data;
        return null;
    }

    pub fn delegate(s: *const Site, name: []const u8) ?Delegate {
        for (s.delegates) |d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }

    pub fn contract(s: *const Site, name: []const u8) ?Contract {
        for (s.contracts) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// The embedded contract whose Wasm has this code hash.
    pub fn contractByHash(s: *const Site, code_hash: types.CodeHash) ?Contract {
        for (s.contracts) |c| if (std.mem.eql(u8, &c.code_hash, &code_hash)) return c;
        return null;
    }
};

pub const Options = struct {
    /// The publisher's public key (the container's parameters): when given,
    /// the signature is checked too, not only the layout.
    public_key: ?[32]u8 = null,
    /// The most the archive may unpack to. A state is at most 50 MiB, but a
    /// compressed archive can unpack to far more.
    max_unpacked: usize = 256 * 1024 * 1024,
};

/// Gets the site's state from `source` and parses it. `source` is anything
/// with `get(gpa, id) !?[]u8` returning a state the caller owns:
/// `*freenet.client.Client`, or an app's own connection type. A site the
/// node doesn't have is `error.SiteNotFound`.
pub fn read(gpa: Allocator, source: anytype, site_id: types.ContractInstanceId, options: Options) !Site {
    const state = (try source.get(gpa, site_id)) orelse return error.SiteNotFound;
    defer gpa.free(state);
    return parse(gpa, state, options);
}

/// Parses a web container's state (`webapp.buildState`'s layout). The site
/// copies what it keeps: `state` may be freed afterwards.
pub fn parse(gpa: Allocator, state: []const u8, options: Options) Error!Site {
    const meta = if (options.public_key) |pk|
        try webapp.verifyState(pk, state)
    else
        try webapp.parseMetadata((try webapp.parseState(state)).metadata);
    if (meta.version == 0) return error.InvalidState;
    const archive = (try webapp.parseState(state)).archive;

    var site: Site = .{
        .arena = .init(gpa),
        .version = meta.version,
        .files = &.{},
        .delegates = &.{},
        .contracts = &.{},
        .app_id = null,
    };
    errdefer site.arena.deinit();
    const a = site.arena.allocator();

    const tar_bytes = try unxz(a, archive, options.max_unpacked);
    site.files = try untar(a, tar_bytes);
    if (site.file("freenet.js")) |js| {
        const table = try parseEmbedded(a, js);
        site.delegates = table.delegates;
        site.contracts = table.contracts;
        site.app_id = table.app_id;
    }
    return site;
}

fn unxz(a: Allocator, xz: []const u8, max: usize) Error![]u8 {
    var in: std.Io.Reader = .fixed(xz);
    var dec = std.compress.xz.Decompress.init(&in, a, &.{}) catch return error.BadArchive;
    defer dec.deinit();
    return dec.reader.allocRemaining(a, .limited(max)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.ArchiveTooLarge,
        else => return error.BadArchive,
    };
}

/// The regular files of a tar archive (directories and links skipped).
fn untar(a: Allocator, bytes: []const u8) Error![]const webapp.File {
    var in: std.Io.Reader = .fixed(bytes);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it: std.tar.Iterator = .init(&in, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    var files: std.ArrayList(webapp.File) = .empty;
    while (it.next() catch return error.BadArchive) |f| {
        if (f.kind != .file) continue;
        const name = try a.dupe(u8, f.name);
        for (files.items) |seen| if (std.mem.eql(u8, seen.name, name)) return error.DuplicateFile;
        var content: std.Io.Writer.Allocating = .init(a);
        it.streamRemaining(f, &content.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return error.BadArchive,
        };
        try files.append(a, .{ .name = name, .data = content.written() });
    }
    return files.items;
}

const Table = struct {
    delegates: []const Delegate,
    contracts: []const Contract,
    app_id: ?[32]u8,
};

const embedded_start = "\nFreenetClient.embedded = {";
const contracts_start = "\n};\nFreenetClient.contracts = {";
const table_end = "\n};\n";
const app_id_start = "FreenetClient.appId = \"";

/// The table freenet-pack appends to the client (tools/pack.zig): its exact
/// layout, after the client's own code. A `freenet.js` without one (a client
/// loaded as a plain file) has an empty table.
fn parseEmbedded(a: Allocator, js: []const u8) Error!Table {
    const start = std.mem.lastIndexOf(u8, js, embedded_start) orelse return .{ .delegates = &.{}, .contracts = &.{}, .app_id = null };
    const after = js[start + embedded_start.len ..];
    const mid = std.mem.indexOf(u8, after, contracts_start) orelse return error.BadEmbeddedTable;
    const delegate_text = after[0..mid];
    const rest = after[mid + contracts_start.len ..];
    const end = std.mem.indexOf(u8, rest, table_end) orelse return error.BadEmbeddedTable;
    const contract_text = rest[0..end];
    const tail = rest[end + table_end.len ..];
    if (!std.mem.startsWith(u8, tail, app_id_start)) return error.BadEmbeddedTable;
    const id_hex = tail[app_id_start.len..];
    if (id_hex.len < 64 + 3 or !std.mem.eql(u8, id_hex[64..][0..3], "\";\n")) return error.BadEmbeddedTable;
    const app_id = try hex32(id_hex[0..64]);

    var delegates: std.ArrayList(Delegate) = .empty;
    var lines = Entries.init(delegate_text);
    while (try lines.next()) |e| {
        const wasm = try base64(a, try e.field("wasm"));
        const parameters = try hexAlloc(a, try e.field("parameters"));
        const key = types.delegateKey(wasm, parameters);
        if (!std.mem.eql(u8, &key.key, &try hex32(try e.field("key")))) return error.BadEmbeddedTable;
        if (!std.mem.eql(u8, &key.code_hash, &try hex32(try e.field("codeHash")))) return error.BadEmbeddedTable;
        try e.only(&.{ "wasm", "key", "codeHash", "parameters" });
        try delegates.append(a, .{ .name = try a.dupe(u8, e.name), .wasm = wasm, .key = key.key, .code_hash = key.code_hash, .parameters = parameters });
    }
    var contracts: std.ArrayList(Contract) = .empty;
    lines = Entries.init(contract_text);
    while (try lines.next()) |e| {
        const wasm = try base64(a, try e.field("wasm"));
        const code_hash = types.codeHash(wasm);
        if (!std.mem.eql(u8, &code_hash, &try hex32(try e.field("codeHash")))) return error.BadEmbeddedTable;
        try e.only(&.{ "wasm", "codeHash" });
        try contracts.append(a, .{ .name = try a.dupe(u8, e.name), .wasm = wasm, .code_hash = code_hash });
    }
    return .{ .delegates = delegates.items, .contracts = contracts.items, .app_id = app_id };
}

/// The entries of one table, one a line:
/// `\n  "<name>": { <field>: "<value>", ... }` with `,` before every one but the first.
const Entries = struct {
    text: []const u8,
    first: bool = true,

    fn init(text: []const u8) Entries {
        return .{ .text = text };
    }

    const max_fields = 4;

    const Entry = struct {
        name: []const u8,
        keys: [max_fields][]const u8 = undefined,
        values: [max_fields][]const u8 = undefined,
        n: usize = 0,

        fn field(e: *const Entry, key: []const u8) Error![]const u8 {
            for (e.keys[0..e.n], e.values[0..e.n]) |k, v| if (std.mem.eql(u8, k, key)) return v;
            return error.BadEmbeddedTable;
        }

        /// No field but these (each once).
        fn only(e: *const Entry, keys: []const []const u8) Error!void {
            if (e.n != keys.len) return error.BadEmbeddedTable;
            for (keys) |k| _ = try e.field(k);
        }
    };

    fn next(it: *Entries) Error!?Entry {
        if (it.text.len == 0) return null;
        var s = it.text;
        if (!it.first) {
            if (s[0] != ',') return error.BadEmbeddedTable;
            s = s[1..];
        }
        it.first = false;
        if (!std.mem.startsWith(u8, s, "\n  \"")) return error.BadEmbeddedTable;
        s = s[4..];
        const name_end = std.mem.indexOfScalar(u8, s, '"') orelse return error.BadEmbeddedTable;
        var e: Entry = .{ .name = s[0..name_end] };
        if (e.name.len == 0) return error.BadEmbeddedTable;
        s = s[name_end + 1 ..];
        if (!std.mem.startsWith(u8, s, ": { ")) return error.BadEmbeddedTable;
        s = s[4..];
        while (true) {
            if (e.n == max_fields) return error.BadEmbeddedTable;
            const colon = std.mem.indexOf(u8, s, ": \"") orelse return error.BadEmbeddedTable;
            const key = s[0..colon];
            for (key) |c| if (!std.ascii.isAlphanumeric(c)) return error.BadEmbeddedTable;
            s = s[colon + 3 ..];
            const close = std.mem.indexOfScalar(u8, s, '"') orelse return error.BadEmbeddedTable;
            e.keys[e.n] = key;
            e.values[e.n] = s[0..close];
            e.n += 1;
            s = s[close + 1 ..];
            if (std.mem.startsWith(u8, s, ", ")) {
                s = s[2..];
            } else if (std.mem.startsWith(u8, s, " }")) {
                s = s[2..];
                break;
            } else return error.BadEmbeddedTable;
        }
        it.text = s;
        return e;
    }
};

fn hex32(text: []const u8) Error![32]u8 {
    var out: [32]u8 = undefined;
    if (text.len != 64) return error.BadEmbeddedTable;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.BadEmbeddedTable;
    _ = std.fmt.hexToBytes(&out, text) catch return error.BadEmbeddedTable;
    return out;
}

fn hexAlloc(a: Allocator, text: []const u8) Error![]u8 {
    if (text.len % 2 != 0) return error.BadEmbeddedTable;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.BadEmbeddedTable;
    const out = try a.alloc(u8, text.len / 2);
    _ = std.fmt.hexToBytes(out, text) catch return error.BadEmbeddedTable;
    return out;
}

fn base64(a: Allocator, text: []const u8) Error![]u8 {
    const d = std.base64.standard.Decoder;
    const n = d.calcSizeForSlice(text) catch return error.BadEmbeddedTable;
    const out = try a.alloc(u8, n);
    d.decode(out, text) catch return error.BadEmbeddedTable;
    return out;
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;
const Ed25519 = std.crypto.sign.Ed25519;

/// A `freenet.js` as freenet-pack writes it (tools/pack.zig), for `files`.
fn packedClient(a: Allocator, client: []const u8, delegates: []const [2][]const u8, contracts: []const [2][]const u8, app_id: [32]u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll(client);
    try w.writeAll("\nFreenetClient.embedded = {");
    for (delegates, 0..) |d, n| {
        const key = types.delegateKey(d[1], &app_id);
        const b64 = try a.alloc(u8, std.base64.standard.Encoder.calcSize(d[1].len));
        try w.print("{s}\n  \"{s}\": {{ wasm: \"{s}\", key: \"{s}\", codeHash: \"{s}\", parameters: \"{s}\" }}", .{
            if (n == 0) "" else ",",              d[0],                                       std.base64.standard.Encoder.encode(b64, d[1]),
            &std.fmt.bytesToHex(key.key, .lower), &std.fmt.bytesToHex(key.code_hash, .lower), &std.fmt.bytesToHex(app_id, .lower),
        });
    }
    try w.writeAll("\n};\nFreenetClient.contracts = {");
    for (contracts, 0..) |c, n| {
        const b64 = try a.alloc(u8, std.base64.standard.Encoder.calcSize(c[1].len));
        try w.print("{s}\n  \"{s}\": {{ wasm: \"{s}\", codeHash: \"{s}\" }}", .{
            if (n == 0) "" else ",", c[0], std.base64.standard.Encoder.encode(b64, c[1]), &std.fmt.bytesToHex(types.codeHash(c[1]), .lower),
        });
    }
    try w.writeAll("\n};\n");
    try w.print("FreenetClient.appId = \"{s}\";\n", .{&std.fmt.bytesToHex(app_id, .lower)});
    return out.written();
}

fn signedSite(a: Allocator, key_pair: Ed25519.KeyPair, version: u32, files: []const webapp.File) ![]u8 {
    return webapp.signState(a, key_pair, version, try webapp.xzCompress(a, try webapp.tar(a, files)));
}

test "a signed site gives back its files, its embedded table and its app id" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(9));
    const app_id: [32]u8 = @splat(0xab);
    // `FreenetClient.embedded = {` in the client's own code must not confuse the reader
    const client = "var FreenetClient = (() => { /* FreenetClient.embedded = { */ })();\n";
    const js = try packedClient(a, client, &.{ .{ "keys", "\x00asm-keys" }, .{ "worker", "\x00asm-worker" } }, &.{.{ "item", "\x00asm-item" }}, app_id);
    const files = [_]webapp.File{
        .{ .name = "index.html", .data = "<script src=\"freenet.js\"></script>" },
        .{ .name = "extra.js", .data = "const extra = [];\n" },
        .{ .name = "freenet.js", .data = js },
    };
    const state = try signedSite(a, kp, 1_780_000_000, &files);

    var site = try parse(testing.allocator, state, .{ .public_key = kp.public_key.toBytes() });
    defer site.deinit();
    try testing.expectEqual(@as(u32, 1_780_000_000), site.version);
    try testing.expectEqual(@as(usize, 3), site.files.len);
    try testing.expectEqualStrings("const extra = [];\n", site.file("extra.js").?);
    try testing.expect(site.file("missing.js") == null);
    try testing.expectEqualSlices(u8, &app_id, &site.app_id.?);

    try testing.expectEqual(@as(usize, 2), site.delegates.len);
    const w = site.delegate("worker").?;
    try testing.expectEqualStrings("\x00asm-worker", w.wasm);
    try testing.expectEqualSlices(u8, &app_id, w.parameters);
    try testing.expectEqualSlices(u8, &types.delegateKey("\x00asm-worker", &app_id).key, &w.key);
    const c = site.contract("item").?;
    try testing.expectEqualSlices(u8, &types.codeHash("\x00asm-item"), &c.code_hash);
    try testing.expectEqualStrings("item", site.contractByHash(c.code_hash).?.name);
    try testing.expect(site.contractByHash(@splat(0)) == null);
}

test "a site without a packed client has an empty table; no table entries is fine too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(3));
    // an archive signed as it is (`--archive`): a stored .xz around a tar
    const archive = try webapp.xzStore(a, try webapp.tar(a, &.{.{ .name = "daemon-x86_64-linux.tar.xz", .data = "bytes" }}));
    var site = try parse(testing.allocator, try webapp.signState(a, kp, 7, archive), .{});
    defer site.deinit();
    try testing.expectEqual(@as(u32, 7), site.version);
    try testing.expect(site.app_id == null);
    try testing.expectEqual(@as(usize, 0), site.delegates.len + site.contracts.len);

    const js = try packedClient(a, "// client\n", &.{}, &.{}, @splat(1));
    var empty = try parse(testing.allocator, try signedSite(a, kp, 8, &.{ .{ .name = "index.html", .data = "x" }, .{ .name = "freenet.js", .data = js } }), .{});
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.delegates.len + empty.contracts.len);
    try testing.expect(empty.app_id != null);
}

test "refusals: another key, a broken layout, a table that doesn't match its Wasm, duplicates, the unpack limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(5));
    const other = try Ed25519.KeyPair.generateDeterministic(@splat(6));
    const state = try signedSite(a, kp, 2, &.{.{ .name = "index.html", .data = "hi" }});

    try testing.expectError(error.BadSignature, parse(testing.allocator, state, .{ .public_key = other.public_key.toBytes() }));
    try testing.expectError(error.InvalidState, parse(testing.allocator, state[0 .. state.len - 1], .{}));
    try testing.expectError(error.InvalidState, parse(testing.allocator, "", .{}));
    // not xz
    try testing.expectError(error.BadArchive, parse(testing.allocator, try webapp.signState(a, kp, 2, "not an archive"), .{}));
    // over the limit (a 1 MiB file, compressed to a few bytes)
    const big = try a.alloc(u8, 1 << 20);
    @memset(big, 'z');
    try testing.expectError(error.ArchiveTooLarge, parse(testing.allocator, try signedSite(a, kp, 2, &.{.{ .name = "index.html", .data = big }}), .{ .max_unpacked = 1 << 19 }));
    // the same name twice
    try testing.expectError(error.DuplicateFile, parse(testing.allocator, try signedSite(a, kp, 2, &.{ .{ .name = "a.js", .data = "1" }, .{ .name = "a.js", .data = "2" } }), .{}));

    // a code hash that isn't the Wasm's, a key that isn't the delegate's, and a cut table
    const good = try packedClient(a, "", &.{.{ "d", "wasm-d" }}, &.{.{ "c", "wasm-c" }}, @splat(2));
    const bad_hash = try std.mem.replaceOwned(u8, a, good, &std.fmt.bytesToHex(types.codeHash("wasm-c"), .lower), &std.fmt.bytesToHex(types.codeHash("wasm-x"), .lower));
    const bad_key = try std.mem.replaceOwned(u8, a, good, &std.fmt.bytesToHex(types.delegateKey("wasm-d", &@as([32]u8, @splat(2))).key, .lower), &@as([64]u8, @splat('0')));
    const extra_field = try std.mem.replaceOwned(u8, a, good, "codeHash: \"", "x: \"1\", codeHash: \"");
    for ([_][]const u8{ bad_hash, bad_key, extra_field, good[0 .. good.len - 5] }) |js| {
        const s = try signedSite(a, kp, 2, &.{ .{ .name = "index.html", .data = "x" }, .{ .name = "freenet.js", .data = js } });
        try testing.expectError(error.BadEmbeddedTable, parse(testing.allocator, s, .{}));
    }
    var ok = try parse(testing.allocator, try signedSite(a, kp, 2, &.{ .{ .name = "index.html", .data = "x" }, .{ .name = "freenet.js", .data = good } }), .{});
    ok.deinit();
}

test "read: a state from any source with get, and a site the node doesn't have" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(4));
    const Source = struct {
        id: types.ContractInstanceId,
        state: []const u8,
        fn get(s: *@This(), gpa: Allocator, id: types.ContractInstanceId) !?[]u8 {
            if (!std.mem.eql(u8, &id, &s.id)) return null;
            return try gpa.dupe(u8, s.state);
        }
    };
    var source: Source = .{ .id = @splat(7), .state = try signedSite(a, kp, 3, &.{.{ .name = "index.html", .data = "hello" }}) };
    var site = try read(testing.allocator, &source, @splat(7), .{});
    defer site.deinit();
    try testing.expectEqualStrings("hello", site.file("index.html").?);
    try testing.expectError(error.SiteNotFound, read(testing.allocator, &source, @splat(8), .{}));
}
