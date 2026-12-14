//! freenet-zig build: the `freenet` module, the `freenet-pack` and
//! `freenet-check-wasm` tools, and helpers apps call from their build.zig:
//!
//!     const freenet = @import("freenet");
//!     const dep = b.dependencyFromBuildZig(freenet, .{});
//!     const my_delegate = freenet.addDelegate(b, dep, .{ .name = "random", .root_source_file = b.path("src/delegate.zig") });
//!     const app = freenet.addWebApp(b, dep, .{
//!         .page = b.path("web/index.html"),
//!         .signing_key = "my-app", // the name given to `fdev website init my-app`
//!         .delegates = &.{my_delegate},
//!     });
//!     b.getInstallStep().dependOn(app.install);
//!     freenet.addTests(b, dep, b.step("test", "Run tests"), .{ .delegates = &.{my_delegate} });
//!
//! See docs/build.md.

const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});

    const mod = b.addModule("freenet", .{ .root_source_file = b.path("src/freenet.zig") });

    const pack = tool(b, mod, "freenet-pack", "tools/pack.zig", target);
    const check = tool(b, mod, "freenet-check-wasm", "tools/check_wasm.zig", target);
    b.installArtifact(pack);
    b.installArtifact(check);

    // Library tests (native) + the built-in web container checked as Wasm.
    const test_step = b.step("test", "Run the library's tests");
    for ([_][]const u8{ "src/freenet.zig", "tools/check_wasm.zig", "tools/pack.zig" }) |path| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .imports = &.{.{ .name = "freenet", .module = mod }},
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
    const webcontainer = wasmCompile(b, mod, "web_container", b.path("src/webcontainer_main.zig"), .safe, &@import("src/abi.zig").contract_exports);
    const run_check = b.addRunArtifact(check);
    run_check.addArg("--contract");
    run_check.addArtifactArg2(webcontainer, .{});
    test_step.dependOn(&run_check.step);

    // The contract js/test.html's `follow` tests run in the page, written next to it as
    // js/test-contract.js (git-ignored): run `zig build test` before opening test.html.
    const test_contract = wasmCompile(b, mod, "test_contract", b.path("js/test_contract.zig"), .safe, &@import("src/abi.zig").contract_exports);
    const embed = b.addRunArtifact(tool(b, mod, "embed_test_contract", "js/embed_test_contract.zig", target));
    embed.addArtifactArg2(test_contract, .{});
    const test_contract_js = embed.addOutputFileArg("test-contract.js");
    const write_js = b.addUpdateSourceFiles();
    write_js.addCopyFileToSource(test_contract_js, "js/test-contract.js");
    test_step.dependOn(&write_js.step);

    // The site reader on a site freenet-pack itself built (tools/site_fixture_test.zig):
    // a fixed key and release, the test contract embedded as a delegate and as a
    // contract (freenet-pack only hashes their bytes).
    const fixture_in = b.addWriteFiles();
    const fixture_pack = b.addRunArtifact(pack);
    fixture_pack.addArg("--web-contract");
    fixture_pack.addArtifactArg2(webcontainer, .{});
    fixture_pack.addArg("--client");
    fixture_pack.addFileArg(b.path("js/freenet.js"));
    fixture_pack.addArg("--key");
    fixture_pack.addFileArg(fixture_in.add("site-test.key", "0707070707070707070707070707070707070707070707070707070707070707\n"));
    fixture_pack.addArgs(&.{ "--version", "1780000000" });
    fixture_pack.addArg("--file");
    fixture_pack.addFileArg2(fixture_in.add("index.html", "<script src=\"freenet.js\"></script>\n"), .{ .prefix = "index.html=" });
    fixture_pack.addArg("--file");
    fixture_pack.addFileArg2(fixture_in.add("extra.js", "const extra = [];\n"), .{ .prefix = "js/extra.js=" });
    fixture_pack.addArg("--delegate");
    fixture_pack.addArtifactArg2(test_contract, .{ .prefix = "lines-delegate=" });
    fixture_pack.addArg("--embed-contract");
    fixture_pack.addArtifactArg2(test_contract, .{ .prefix = "lines=" });
    fixture_pack.addArg("--out-dir");
    const fixture_site = fixture_pack.addOutputDirectoryArg2("site", .{});
    const fixture = b.addWriteFiles();
    _ = fixture.addCopyFile(fixture_site.path(b, "state.bin"), "state.bin");
    _ = fixture.addCopyFile(fixture_site.path(b, "params.bin"), "params.bin");
    _ = fixture.addCopyFile(fixture_site.path(b, "web_container.wasm"), "web_container.wasm");
    _ = fixture.addCopyFile(test_contract.getEmittedBin(), "lines.wasm");
    const fixture_zig = fixture.add("fixture.zig",
        \\pub const state = @embedFile("state.bin");
        \\pub const params = @embedFile("params.bin");
        \\pub const web_container = @embedFile("web_container.wasm");
        \\pub const lines = @embedFile("lines.wasm");
        \\
    );
    const fixture_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/site_fixture_test.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "freenet", .module = mod },
            .{ .name = "fixture", .module = b.createModule(.{ .root_source_file = fixture_zig }) },
        },
    }) });
    test_step.dependOn(&b.addRunArtifact(fixture_test).step);

    // The library's tests compiled (not run) for the other systems a native program runs on:
    // the client's sockets, timeouts and shutdown, the grants' files. No VM: their kernels
    // are tested by the people who run them.
    const cross_step = b.step("test-cross", "Compile the library's tests for Windows and Linux (not run)");
    for ([_][]const u8{ "x86_64-windows", "aarch64-windows", "x86_64-linux-musl", "aarch64-linux-musl" }) |triple| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/freenet.zig"),
            .target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch unreachable),
        }) });
        cross_step.dependOn(&t.step);
    }
}

fn tool(b: *Build, mod: *Build.Module, name: []const u8, path: []const u8, target: Build.ResolvedTarget) *Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "freenet", .module = mod }},
        }),
    });
}

fn wasmCompile(
    b: *Build,
    freenet_module: *Build.Module,
    name: []const u8,
    root: Build.LazyPath,
    optimize: std.lang.Optimize,
    exports: []const []const u8,
) *Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = root,
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = optimize,
            // The node refuses Wasm with debug sections, which `.safe` would keep.
            .strip = true,
            .imports = &.{.{ .name = "freenet", .module = freenet_module }},
        }),
    });
    exe.entry = .disabled; // a set of exports, no _start
    // Export exactly the ABI (`memory` is always exported). `rdynamic` would
    // also leak toolchain symbols such as `__stack_pointer`.
    exe.root_module.export_symbol_names = exports;
    return exe;
}

// ---- helpers for apps ----------------------------------------------------------

pub const ModuleOptions = struct {
    /// Artifact name; for delegates also the name the page uses:
    /// `client.delegate("<name>")`.
    name: []const u8,
    root_source_file: Build.LazyPath,
    /// `.safe` keeps bounds and overflow checks, which matter for code that
    /// handles input from other peers. `.small` drops them for size.
    optimize: std.lang.Optimize = .safe,
};

/// Compiles a delegate to Wasm. The root file imports `freenet` and calls
/// `freenet.exportDelegate(@This())`.
pub fn addDelegate(b: *Build, dep: *Build.Dependency, options: ModuleOptions) *Build.Step.Compile {
    return wasmCompile(b, dep.module("freenet"), options.name, options.root_source_file, options.optimize, &@import("src/abi.zig").delegate_exports);
}

/// Compiles a contract to Wasm. The root file imports `freenet` and calls
/// `freenet.exportContract(@This())`.
pub fn addContract(b: *Build, dep: *Build.Dependency, options: ModuleOptions) *Build.Step.Compile {
    return wasmCompile(b, dep.module("freenet"), options.name, options.root_source_file, options.optimize, &@import("src/abi.zig").contract_exports);
}

pub const File = struct { name: []const u8, path: Build.LazyPath };

pub const WebAppOptions = struct {
    /// The page, packed as `index.html`. Put `<script src="freenet.js"></script>`
    /// in it to get the client and the embedded delegates.
    page: Build.LazyPath,
    /// The *name* of the publisher's signing key, as given to
    /// `fdev website init <name>` (see docs/web-apps.md). It's looked up in
    /// the building user's freenet config, so the same build file works on every
    /// machine that has the key. It decides the app's id and who may publish
    /// updates.
    signing_key: []const u8,
    /// Sign with a key derived from `signing_key` for this label instead
    /// (freenet-pack `--derive`): one key, a site of its own per label, for an
    /// app that must move to a new address now and then (docs/web-apps.md).
    key_label: ?[]const u8 = null,
    /// Release number; each release must be higher than the one before.
    /// Default: the Unix time of the build.
    version: ?u32 = null,
    /// Delegates (from `addDelegate`) to embed, by artifact name:
    /// `client.delegate("<name>")`.
    delegates: []const *Build.Step.Compile = &.{},
    /// Contracts (from `addContract`) whose code the page needs, by artifact
    /// name: `client.contract("<name>", parameters)`.
    contracts: []const *Build.Step.Compile = &.{},
    /// More files for the archive (CSS, images, more pages).
    files: []const File = &.{},
    /// Directory under the install prefix for the publishable output.
    install_dir: []const u8 = "site",
};

pub const WebApp = struct {
    /// The web-app contract (the built-in content-addressed web container).
    contract: *Build.Step.Compile,
    /// Output directory: web_container.wasm, state.bin, params.bin (the
    /// public key), web.tar.xz, site.txt.
    output: Build.LazyPath,
    /// Installs `output` to `<prefix>/<install_dir>` and the delegates and
    /// contracts to `<prefix>/bin`.
    install: *Build.Step,
};

/// Packs a page and its delegates into a publishable web app using the
/// built-in web-container contract.
pub fn addWebApp(b: *Build, dep: *Build.Dependency, options: WebAppOptions) WebApp {
    const contract = webContainer(b, dep);

    const run = b.addRunArtifact(dep.artifact("freenet-pack"));
    run.addArg("--web-contract");
    run.addArtifactArg2(contract, .{});
    run.addArg("--client");
    run.addFileArg(dep.path("js/freenet.js"));
    run.addArgs(&.{ "--key", options.signing_key });
    if (options.key_label) |label| run.addArgs(&.{ "--derive", label });
    // The key is read from outside the build, so a cached result could be
    // for another key; always pack again (every build is a new release).
    run.has_side_effects = true;
    if (options.version) |v| {
        run.addArg("--version");
        run.addArg(b.fmt("{d}", .{v}));
    }
    run.addArg("--file");
    run.addFileArg2(options.page, .{ .prefix = "index.html=" });
    for (options.files) |f| {
        run.addArg("--file");
        run.addFileArg2(f.path, .{ .prefix = b.fmt("{s}=", .{f.name}) });
    }
    for (options.delegates) |d| {
        run.addArg("--delegate");
        run.addArtifactArg2(d, .{ .prefix = b.fmt("{s}=", .{d.name}) });
    }
    for (options.contracts) |c| {
        run.addArg("--embed-contract");
        run.addArtifactArg2(c, .{ .prefix = b.fmt("{s}=", .{c.name}) });
    }
    run.addArg("--out-dir");
    const output = run.addOutputDirectoryArg2("site", .{});

    const install = b.step(b.fmt("install-{s}", .{options.install_dir}), "Install the packed web app");
    install.dependOn(&b.addInstallDirectory(.{ .source_dir = output, .install_dir = .prefix, .install_subdir = options.install_dir }).step);
    for (options.delegates) |d| install.dependOn(&b.addInstallArtifact(d, .{}).step);
    for (options.contracts) |c| install.dependOn(&b.addInstallArtifact(c, .{}).step);

    return .{ .contract = contract, .output = output, .install = install };
}

fn webContainer(b: *Build, dep: *Build.Dependency) *Build.Step.Compile {
    return wasmCompile(b, dep.module("freenet"), "web_container", dep.path("src/webcontainer_main.zig"), .safe, &@import("src/abi.zig").contract_exports);
}

/// The id the web app signed with `signing_key` gets (a text file: base58, as
/// in its URL `/v1/contract/web/<id>/`). It depends only on the key and the
/// web container, not on the page, so other build steps can use it before the
/// page is built, for instance to link back to the app from content it creates.
/// Like `addWebApp`, it needs the key on the building machine.
pub fn addAppId(b: *Build, dep: *Build.Dependency, signing_key: []const u8) Build.LazyPath {
    return appId(b, dep, signing_key, null);
}

/// The id of the web app signed with the key derived from `signing_key` for
/// `label` (`key_label` in `addWebApp`): known before the site is built or
/// published, so one release can name the address of the next.
pub fn addDerivedAppId(b: *Build, dep: *Build.Dependency, signing_key: []const u8, label: []const u8) Build.LazyPath {
    return appId(b, dep, signing_key, label);
}

/// The public key (base58, in a text file) of `signing_key`, or of the key
/// derived from it for `label`: what the web container checks a release's
/// signature with. A program that reads the app's state through a node can
/// check it itself with it (`webapp.verifyState`), not trusting the node.
pub fn addPublicKey(b: *Build, dep: *Build.Dependency, signing_key: []const u8, label: ?[]const u8) Build.LazyPath {
    const run = b.addRunArtifact(dep.artifact("freenet-pack"));
    run.addArgs(&.{ "--key", signing_key });
    if (label) |l| run.addArgs(&.{ "--derive", l });
    run.has_side_effects = true; // the key is read from outside the build
    run.addArg("--public-key-out");
    return run.addOutputFileArg2("public_key.txt", .{});
}

fn appId(b: *Build, dep: *Build.Dependency, signing_key: []const u8, label: ?[]const u8) Build.LazyPath {
    const run = b.addRunArtifact(dep.artifact("freenet-pack"));
    run.addArg("--web-contract");
    run.addArtifactArg2(webContainer(b, dep), .{});
    run.addArgs(&.{ "--key", signing_key });
    if (label) |l| run.addArgs(&.{ "--derive", l });
    run.has_side_effects = true; // the key is read from outside the build
    run.addArg("--app-id-out");
    return run.addOutputFileArg2("app_id.txt", .{});
}

pub const SignedArchiveOptions = struct {
    /// The signing key's name (or a key file), as for `addWebApp`. Give it a
    /// key of its own: the same key and container make the same id, so a key
    /// that also signs a web app would put both at one address.
    signing_key: []const u8,
    /// Sign with a key derived from `signing_key` for this label, as for `addWebApp`.
    key_label: ?[]const u8 = null,
    /// A stored .xz around a tar (`freenet.webapp.xzStore(freenet.webapp.tar(...))`),
    /// made by the build. Signed as it is: nothing is added or rewritten.
    archive: Build.LazyPath,
    /// Release number; each must be higher than the one before. Default: the
    /// Unix time of the build.
    version: ?u32 = null,
};

pub const SignedArchive = struct {
    /// The web container (the same contract `addWebApp` uses).
    contract: *Build.Step.Compile,
    /// Output directory: web_container.wasm, state.bin, params.bin (the public
    /// key), site.txt.
    output: Build.LazyPath,
};

/// Signs an archive the build made into the built-in web container: files
/// that aren't an app (downloads, a static page), at an address fixed by the
/// key (`addAppId`), each release replacing the one before. Unlike
/// `addWebApp`, nothing is added (no `freenet.js`) and no reference is
/// rewritten (no `?v=`), so the archive's bytes don't depend on the release
/// number. Like `addWebApp`, it needs the key on the building machine.
pub fn addSignedArchive(b: *Build, dep: *Build.Dependency, options: SignedArchiveOptions) SignedArchive {
    const contract = webContainer(b, dep);
    const run = b.addRunArtifact(dep.artifact("freenet-pack"));
    run.addArg("--web-contract");
    run.addArtifactArg2(contract, .{});
    run.addArgs(&.{ "--key", options.signing_key });
    if (options.key_label) |label| run.addArgs(&.{ "--derive", label });
    run.has_side_effects = true; // the key is read from outside the build
    if (options.version) |v| {
        run.addArg("--version");
        run.addArg(b.fmt("{d}", .{v}));
    }
    run.addArg("--archive");
    run.addFileArg(options.archive);
    run.addArg("--out-dir");
    return .{ .contract = contract, .output = run.addOutputDirectoryArg2("signed", .{}) };
}

pub const TestOptions = struct {
    /// Native unit tests: Zig files whose tests use `freenet.testing`.
    sources: []const Build.LazyPath = &.{},
    /// Compiled delegates to check against the ABI.
    delegates: []const *Build.Step.Compile = &.{},
    /// Compiled contracts to check against the ABI.
    contracts: []const *Build.Step.Compile = &.{},
};

/// Native unit tests for your delegates/contracts plus ABI checks of the
/// compiled Wasm, added to `step` (usually your `test` step).
pub fn addTests(b: *Build, dep: *Build.Dependency, step: *Build.Step, options: TestOptions) void {
    for (options.sources) |src| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = src,
            .target = b.graph.host,
            .imports = &.{.{ .name = "freenet", .module = dep.module("freenet") }},
        }) });
        step.dependOn(&b.addRunArtifact(t).step);
    }
    if (options.delegates.len + options.contracts.len > 0) {
        const check = b.addRunArtifact(dep.artifact("freenet-check-wasm"));
        if (options.delegates.len > 0) check.addArg("--delegate");
        for (options.delegates) |d| check.addArtifactArg2(d, .{});
        if (options.contracts.len > 0) check.addArg("--contract");
        for (options.contracts) |c| check.addArtifactArg2(c, .{});
        step.dependOn(&check.step);
    }
}
