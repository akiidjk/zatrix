const std = @import("std");
const math_ffi = @import("native/ratex/build_ffi.zig");

const Calls = enum { off, native };

/// A library or a helper that has to be beside the program.
const Sidecar = struct { name: []const u8, path: std.Build.LazyPath };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const crypto_enabled = b.option(bool, "crypto", "Enable E2EE via matrix_crypto") orelse false;
    const math_enabled = b.option(bool, "math", "Draw formulas with RaTeX, which needs Rust. Without it they are lines of Unicode text") orelse false;
    const fuzz_rounds = b.option(usize, "fuzz-rounds", "Damaged sound files to try in the tests") orelse 300;
    const require_decoders = b.option(bool, "require-decoders", "Fail tests that need the decoders of the system instead of skipping them") orelse false;
    const calls = b.option(Calls, "calls", "Voice and video calls: off, or native with the media helper zatrix-rtc-peer. Native on Linux, as the others cannot run it yet") orelse if (target.result.os.tag == .linux) Calls.native else Calls.off;
    const rtc_prefix = b.option([]const u8, "rtc-prefix", "Where native/rtc/CMakeLists.txt installed the adapter for call rooms");
    const test_filters = b.option([]const []const u8, "test-filter", "Run only these tests") orelse &.{};
    const test_shards = b.option(usize, "test-shards", "Split the tests over this many processes at the same time") orelse 1;
    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const sdk = b.dependency("matrix_sdk", .{ .sqlite = true, .crypto = crypto_enabled, .target = target, .optimize = optimize });
    // Zig 0.17.0 panics in Dependency.module before retrying missing lazy SDK dependencies. All options
    // come before, as Zig refuses any that it has not seen when this returns.
    if (b.graph.needed_lazy_dependencies.count() != 0) return;
    const build_options = b.addOptions();
    // Release tags have to match it.
    const version: []const u8 = @import("build.zig.zon").version;
    build_options.addOption([]const u8, "version", version);
    build_options.addOption(bool, "crypto_enabled", crypto_enabled);
    build_options.addOption(bool, "calls_native", calls == .native);
    build_options.addOption(bool, "math_enabled", math_enabled);
    const build_options_mod = build_options.createModule();
    // The probes have no use for pictures of formulas.
    const probe_options = b.addOptions();
    probe_options.addOption(bool, "crypto_enabled", crypto_enabled);
    probe_options.addOption(bool, "calls_native", calls == .native);
    probe_options.addOption(bool, "math_enabled", false);
    const probe_options_mod = probe_options.createModule();
    // The tests start the program, so they are a module of their own. The fast ones do without it.
    const test_options = b.addOptions();
    const fast_options = b.addOptions();
    for ([_]*std.Build.Step.Options{ test_options, fast_options }) |options| {
        options.addOption([]const u8, "version", version);
        options.addOption(bool, "crypto_enabled", crypto_enabled);
        options.addOption(bool, "calls_native", calls == .native);
        options.addOption(bool, "math_enabled", math_enabled);
        options.addOption(usize, "fuzz_rounds", fuzz_rounds);
        options.addOption(bool, "require_decoders", require_decoders);
    }
    fast_options.addOption(?[]const u8, "helper_exe", null);
    // The names and keywords of the emojis are part of the binary.
    b.getInstallStep().dependOn(&b.addInstallFile(b.path("src/ui/emoji-LICENSE.txt"), "share/licenses/unicode/LICENSE.txt").step);
    const rtc_adapter = b.addTranslateC(.{ .root_source_file = b.path("native/rtc/common/adapter.h"), .target = target, .optimize = optimize }).createModule();
    const rtc_peer = buildRtcHelper(b, "zatrix-rtc-peer", rtc_adapter, target, optimize, null);
    // Without shared memory the other systems cannot run it.
    for ([_]*std.Build.Step.Options{ test_options, fast_options }) |options| {
        if (target.result.os.tag == .linux) options.addOptionPath("rtc_peer_exe", rtc_peer.getEmittedBin()) else options.addOption([]const u8, "rtc_peer_exe", "");
    }
    const webp = buildWebp(b, target, optimize);
    const sound = buildSound(b, target, optimize);
    var sidecars: std.ArrayList(Sidecar) = .empty;
    const math: ?Math = if (math_enabled) buildMath(b, target, optimize) orelse return else null;
    if (math) |built| sidecars.append(b.allocator, built.sidecar) catch @panic("OOM");
    var modules: [3]*std.Build.Module = undefined;
    for (&modules, [_]*std.Build.Module{ build_options_mod, test_options.createModule(), fast_options.createModule() }) |*module, options| {
        module.* = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "nanoui", .module = nanoui.module("nanoui") },
                .{ .name = "build_options", .module = options },
                .{ .name = "matrix", .module = sdk.module("matrix") },
                .{ .name = "matrix_sqlite", .module = sdk.module("matrix_sqlite") },
            },
        });
        if (crypto_enabled) module.*.addImport("matrix_crypto", sdk.module("matrix_crypto"));
        module.*.addImport("rtc_adapter", rtc_adapter);
        linkSecretStore(module.*, target.result.os.tag);
        module.*.linkLibrary(webp);
        module.*.linkLibrary(sound);
        if (math) |built| {
            module.*.addObjectFile(built.linked);
            for (built.rpaths) |rpath| module.*.addRPathSpecial(rpath);
        }
    }
    const crypto_lib_name: []const u8 = switch (target.result.os.tag) {
        .macos => "libmatrix_crypto.dylib",
        .windows => "matrix_crypto.dll",
        else => "libmatrix_crypto.so",
    };
    const crypto_lib: ?std.Build.LazyPath = if (crypto_enabled) blk: {
        const lib = sdk.namedLazyPath("matrix_crypto_library");
        sidecars.append(b.allocator, .{ .name = crypto_lib_name, .path = lib }) catch @panic("OOM");
        break :blk lib;
    } else null;
    installNotices(b, nanoui, "nanoui", &.{
        "LICENSE",
        "THIRD_PARTY_NOTICES.md",
        "third_party/licenses/GPUI-Apache-2.0.txt",
        "third_party/licenses/GPUI-Kit-Apache-2.0.txt",
        "third_party/licenses/Unicode-3.0.txt",
        "third_party/licenses/Windows-Terminal-MIT.txt",
        "third_party/licenses/brotli-MIT.txt",
        "third_party/licenses/gpui-motion-MIT.txt",
        "third_party/licenses/mygo-MIT.txt",
    });
    installNotices(b, sdk, "matrix-sdk-zig", &.{"LICENSE"});
    b.getInstallStep().dependOn(&b.addInstallFile(b.path("native/licenses/zig-MIT.txt"), "share/licenses/zig/LICENSE.txt").step);
    const rust_notices = installRustNotices(b, target, if (crypto_enabled) sdk else null, math_enabled);
    for (sidecars.items) |sidecar| b.getInstallStep().dependOn(if (target.result.os.tag == .windows)
        &b.addInstallBinFile(sidecar.path, sidecar.name).step
    else
        &b.addInstallLibFile(sidecar.path, sidecar.name).step);
    const exe = b.addExecutable(.{ .name = "zatrix", .root_module = modules[0], .win32_manifest = b.path("packaging/windows/zatrix.manifest") });
    if (target.result.os.tag == .windows) {
        exe.subsystem = .windows;
        const numbers = std.SemanticVersion.parse(version) catch @panic("bad version in build.zig.zon");
        exe.root_module.addWin32ResourceFile(.{ .file = b.path("packaging/windows/zatrix.rc"), .flags = &.{
            b.fmt("/dZATRIX_VERSION=\"{s}\"", .{version}),
            b.fmt("/dZATRIX_NUMBERS={d},{d},{d},0", .{ numbers.major, numbers.minor, numbers.patch }),
        } });
    }
    b.installArtifact(exe);
    if (target.result.os.tag == .linux) for ([_][2][]const u8{
        .{ "desktop/org.zatrix.Zatrix.desktop", "share/applications/org.zatrix.Zatrix.desktop" },
        .{ "desktop/org.zatrix.Zatrix.metainfo.xml", "share/metainfo/org.zatrix.Zatrix.metainfo.xml" },
        .{ "docs/logo.svg", "share/icons/hicolor/scalable/apps/org.zatrix.Zatrix.svg" },
    }) |file| b.getInstallStep().dependOn(&b.addInstallFile(b.path(file[0]), file[1]).step);
    // The app looks for the helper beside itself, and has no calls without it.
    if (calls == .native) b.getInstallStep().dependOn(installRtcHelper(b, rtc_peer, null));
    b.step("rtc-peer", "Install the media helper for direct calls").dependOn(installRtcHelper(b, rtc_peer, null));
    b.step("rtc-sfu", "Install the media helper for call rooms, which needs the LiveKit adapter in -Drtc-prefix").dependOn(if (rtc_prefix != null)
        installRtcHelper(b, buildRtcHelper(b, "zatrix-rtc-sfu", rtc_adapter, target, optimize, rtc_prefix), rtc_prefix)
    else
        &b.addFail("rtc-sfu needs -Drtc-prefix, see native/rtc/CMakeLists.txt").step);
    // `zig build run` starts the program from the cache, where the helper has to be beside it too.
    var beside = sidecars.clone(b.allocator) catch @panic("OOM");
    if (calls == .native) beside.append(b.allocator, .{ .name = rtc_peer.out_filename, .path = rtc_peer.getEmittedBin() }) catch @panic("OOM");
    const run_bin = withSidecars(b, beside.items, exe, "zatrix");
    test_options.addOptionPath("helper_exe", run_bin);
    if (target.result.os.tag == .windows) {
        const sandbox_probe = b.addExecutable(.{ .name = "zatrix-sandbox-probe", .root_module = b.createModule(.{
            .root_source_file = b.path("src/sandbox_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        // A console would need a second process, which the sandbox denies.
        sandbox_probe.subsystem = .windows;
        for ([_]*std.Build.Step.Options{ test_options, fast_options }) |options| options.addOptionPath("sandbox_probe", sandbox_probe.getEmittedBin());
    }
    if (target.result.os.tag == .macos) {
        const sandbox_probe = b.addExecutable(.{ .name = "zatrix-sandbox-probe", .root_module = b.createModule(.{
            .root_source_file = b.path("src/sandbox_probe_macos.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        for ([_]*std.Build.Step.Options{ test_options, fast_options }) |options| options.addOptionPath("sandbox_probe", sandbox_probe.getEmittedBin());
    }
    const run = if (beside.items.len > 0) b.addRunFile(run_bin) else b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open Zatrix").dependOn(&run.step);
    const check = b.step("check", "Check formatting and compile Zatrix");
    const fmt = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig"), b.path("build.zig.zon"), b.path("native/ratex/build_ffi.zig"), b.path("native/licenses/rust.zig") }, .check = true });
    check.dependOn(&fmt.step);
    check.dependOn(&exe.step);
    if (calls == .native) check.dependOn(&rtc_peer.step);
    const tests = b.addTest(.{ .root_module = modules[1], .filters = test_filters });
    const test_step = b.step("test", "Run headless interaction tests");
    const fast_tests = b.addTest(.{
        .name = "test-fast",
        .root_module = modules[2],
        .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
    });
    const run_fast = if (sidecars.items.len > 0) b.addRunFile(withSidecars(b, sidecars.items, fast_tests, "zatrix-test")) else b.addRunArtifact(fast_tests);
    run_fast.has_side_effects = true;
    run_fast.addArgs(test_filters);
    run_fast.addPassthruArgs();
    b.step("test-fast", "Run the tests that need no helper program, filtered by the arguments after --").dependOn(&run_fast.step);
    if (test_shards > 1) {
        const sharded_tests = b.addTest(.{
            .name = "test-sharded",
            .root_module = modules[1],
            .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
        });
        const sharded_bin = if (sidecars.items.len > 0) withSidecars(b, sidecars.items, sharded_tests, "zatrix-test") else null;
        for (0..test_shards) |shard| {
            const run_shard = if (sharded_bin) |bin| b.addRunFile(bin) else b.addRunArtifact(sharded_tests);
            run_shard.has_side_effects = true;
            // One that has the terminal waits for the others that have it.
            run_shard.expectExitCode(0);
            run_shard.addArg(b.fmt("--shard={d}/{d}", .{ shard, test_shards }));
            run_shard.addArgs(test_filters);
            test_step.dependOn(&run_shard.step);
        }
    } else if (sidecars.items.len > 0) {
        const run_tests = b.addRunFile(withSidecars(b, sidecars.items, tests, "zatrix-test"));
        run_tests.enableTestRunnerMode();
        test_step.dependOn(&run_tests.step);
    } else {
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("src/synapse.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "nanoui", .module = nanoui.module("nanoui") },
            .{ .name = "build_options", .module = probe_options_mod },
            .{ .name = "matrix", .module = sdk.module("matrix") },
            .{ .name = "matrix_sqlite", .module = sdk.module("matrix_sqlite") },
        },
    });
    linkSecretStore(probe_mod, target.result.os.tag);
    probe_mod.linkLibrary(webp);
    probe_mod.linkLibrary(sound);
    if (crypto_enabled) probe_mod.addImport("matrix_crypto", sdk.module("matrix_crypto"));
    const probe = b.addExecutable(.{
        .name = "zatrix-synapse",
        .root_module = probe_mod,
    });
    const synapse = b.addSystemCommand(&.{"sh"});
    synapse.addFileArg(b.path("src/synapse.sh"));
    synapse.addDirectoryArg(sdk.path("infra/synapse"));
    if (crypto_lib) |lib| {
        // The loader looks for the library beside each probe.
        const probe_files = b.addWriteFiles();
        _ = probe_files.addCopyFile(lib, crypto_lib_name);
        synapse.addFileArg(probe_files.addCopyFile(probe.getEmittedBin(), "zatrix-synapse"));
        const crypto_probe = b.addExecutable(.{ .name = "zatrix-synapse-crypto", .root_module = b.createModule(.{
            .root_source_file = b.path("src/synapse_crypto.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "nanoui", .module = nanoui.module("nanoui") },
                .{ .name = "build_options", .module = probe_options_mod },
                .{ .name = "matrix", .module = sdk.module("matrix") },
                .{ .name = "matrix_sqlite", .module = sdk.module("matrix_sqlite") },
                .{ .name = "matrix_crypto", .module = sdk.module("matrix_crypto") },
            },
        }) });
        crypto_probe.root_module.linkLibrary(webp);
        crypto_probe.root_module.linkLibrary(sound);
        synapse.addFileArg(probe_files.addCopyFile(crypto_probe.getEmittedBin(), "zatrix-synapse-crypto"));
    } else synapse.addArtifactArg(probe);
    synapse.has_side_effects = true;
    b.step("synapse", "Exercise registration and sign-in against disposable Synapse").dependOn(&synapse.step);
    const secret_mod = b.createModule(.{
        .root_source_file = b.path("src/secret_store_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    linkSecretStore(secret_mod, target.result.os.tag);
    const secret_probe = b.addExecutable(.{ .name = "zatrix-secret-store-probe", .root_module = secret_mod });
    // Linux needs a disposable keyring daemon around the probe.
    const secret_store_test = if (target.result.os.tag == .linux) blk: {
        const script = b.addSystemCommand(&.{"sh"});
        script.addFileArg(b.path("src/secret_store_test.sh"));
        script.addArtifactArg(secret_probe);
        break :blk script;
    } else b.addRunArtifact(secret_probe);
    secret_store_test.has_side_effects = true;
    b.step("test-secret-store", "Exercise the live OS secret store with disposable items").dependOn(&secret_store_test.step);
    const notify_probe = b.addExecutable(.{
        .name = "zatrix-notify-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/notify_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const notify_test = b.addSystemCommand(&.{"sh"});
    notify_test.addFileArg(b.path("src/notify_test.sh"));
    notify_test.addArtifactArg(notify_probe);
    notify_test.addFileArg(b.path("src/notify_server.py"));
    notify_test.has_side_effects = true;
    b.step("test-notify", "Exercise the Linux notification adapter against a fake server on a private bus").dependOn(&notify_test.step);
    const ci = b.step("ci", "Run all foundation checks");
    ci.dependOn(check);
    ci.dependOn(test_step);
    // A new crate without a license text has to fail here and not in a release.
    if (rust_notices) |step| ci.dependOn(step);

    // The call rooms alone, which are part of `test` too. The root is a file of its own, so it needs its own module.
    const rtc_options = b.addOptions();
    rtc_options.addOption([]const u8, "version", version);
    rtc_options.addOption(bool, "calls_native", calls == .native);
    rtc_options.addOption(bool, "crypto_enabled", crypto_enabled);
    rtc_options.addOption(bool, "math_enabled", false);
    rtc_options.addOption(usize, "fuzz_rounds", fuzz_rounds);
    rtc_options.addOption(bool, "require_decoders", require_decoders);
    rtc_options.addOption(?[]const u8, "helper_exe", null);
    const rtc_mod = b.createModule(.{
        .root_source_file = b.path("src/rtc_test_root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "nanoui", .module = nanoui.module("nanoui") },
            .{ .name = "build_options", .module = rtc_options.createModule() },
            .{ .name = "matrix", .module = sdk.module("matrix") },
            .{ .name = "matrix_sqlite", .module = sdk.module("matrix_sqlite") },
        },
    });
    if (crypto_enabled) rtc_mod.addImport("matrix_crypto", sdk.module("matrix_crypto"));
    linkSecretStore(rtc_mod, target.result.os.tag);
    rtc_mod.linkLibrary(webp);
    rtc_mod.linkLibrary(sound);
    const rtc_tests = b.addTest(.{ .name = "test-rtc", .root_module = rtc_mod, .filters = &.{"rtc_"} });
    b.step("test-rtc", "Run the tests of the call rooms").dependOn(&b.addRunArtifact(rtc_tests).step);
}

/// The program in a folder with the libraries that it loads.
fn withSidecars(b: *std.Build, sidecars: []const Sidecar, program: *std.Build.Step.Compile, name: []const u8) std.Build.LazyPath {
    if (sidecars.len == 0) return program.getEmittedBin();
    const files = b.addWriteFiles();
    for (sidecars) |sidecar| _ = files.addCopyFile(sidecar.path, sidecar.name);
    return files.addCopyFile(program.getEmittedBin(), b.fmt("{s}{s}", .{ name, program.rootModuleTarget().exeFileExt() }));
}

const Math = struct { sidecar: Sidecar, linked: std.Build.LazyPath, rpaths: []const []const u8 };

/// RaTeX behind a C ABI, from `native/ratex`. Null where it cannot be built, and then the build fails.
fn buildMath(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?Math {
    const spec = math_ffi.resolve(b.graph.host.result, target.result) orelse {
        const fail = b.addFail(math_ffi.unsupported);
        b.getInstallStep().dependOn(&fail.step);
        for ([_][]const u8{ "ci", "check", "test", "test-fast", "run" }) |name| b.step(name, math_ffi.unsupported).dependOn(&fail.step);
        return null;
    };
    const cargo = b.addRunArtifact(b.addExecutable(.{ .name = "build-zatrix-math", .root_module = b.createModule(.{
        .root_source_file = b.path("native/ratex/build_ffi.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    }) }));
    cargo.setName("build zatrix_math with Cargo");
    cargo.setCwd(b.path("native/ratex"));
    cargo.addArgs(&.{ spec.rust_target, if (optimize == .debug) "dev" else "release", spec.link_arg });
    cargo.addDirectoryArg2(.cache_root, .{ .make_absolute = true });
    cargo.addArg(spec.library);
    const library = cargo.addOutputFileArg2(spec.library, .{ .make_absolute = true });
    const linked = if (spec.import_library) |name| linked: {
        cargo.addArg(name);
        break :linked cargo.addOutputFileArg2(name, .{ .make_absolute = true });
    } else library;
    for ([_][]const u8{ "Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "src/lib.rs" }) |file| {
        cargo.addFileInput(b.path(b.fmt("native/ratex/{s}", .{file})));
    }
    for ([_][]const u8{ "NOTICE.txt", "OFL.txt" }) |file| {
        b.getInstallStep().dependOn(&b.addInstallFile(b.path(b.fmt("native/ratex/licenses/{s}", .{file})), b.fmt("share/licenses/katex-fonts/{s}", .{file})).step);
    }
    return .{ .sidecar = .{ .name = spec.library, .path = library }, .linked = linked, .rpaths = spec.rpaths };
}

/// The host with an adapter: that in C++ for call rooms, a shared library in `prefix`, or else the one for direct calls.
fn buildRtcHelper(b: *std.Build, name: []const u8, adapter: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, prefix: ?[]const u8) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("src/calls/rtc_helper_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "rtc_adapter", .module = adapter }},
    });
    if (prefix) |path| {
        module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ path, "lib" }) });
        module.linkSystemLibrary(b.fmt("{s}-adapter", .{name}), .{ .use_pkg_config = .no });
        module.addRPathSpecial(if (target.result.os.tag == .macos) "@loader_path/../lib" else "$ORIGIN/../lib");
    } else {
        module.addObject(b.addObject(.{ .name = "zatrix-rtc-peer-adapter", .root_module = b.createModule(.{
            .root_source_file = b.path("src/calls/rtc_peer_adapter.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "rtc_adapter", .module = adapter }},
        }) }));
        module.addIncludePath(b.dependency("miniaudio", .{}).path("."));
        module.addCSourceFile(.{ .file = b.path("src/speaker.c"), .flags = speaker_flags });
    }
    return b.addExecutable(.{ .name = name, .root_module = module });
}

/// The libraries of `prefix` go with the helper.
fn installRtcHelper(b: *std.Build, helper: *std.Build.Step.Compile, prefix: ?[]const u8) *std.Build.Step {
    const install = b.addInstallArtifact(helper, .{});
    if (prefix) |path| install.step.dependOn(&b.addInstallDirectory(.{
        .source_dir = .{ .cwd_relative = b.pathJoin(&.{ path, "lib" }) },
        .install_dir = .lib,
        .install_subdir = "",
    }).step);
    return &install.step;
}

/// The decoder of libwebp. Files for other processors compile to nothing.
fn buildWebp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const source = b.dependency("libwebp", .{});
    installNotices(b, source, "libwebp", &.{ "COPYING", "PATENTS" });
    const module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    module.addIncludePath(source.path("."));
    module.addCSourceFiles(.{ .root = source.path("src"), .files = &.{
        "dec/alpha_dec.c",             "dec/buffer_dec.c",             "dec/frame_dec.c",
        "dec/idec_dec.c",              "dec/io_dec.c",                 "dec/quant_dec.c",
        "dec/tree_dec.c",              "dec/vp8_dec.c",                "dec/vp8l_dec.c",
        "dec/webp_dec.c",              "dsp/alpha_processing.c",       "dsp/alpha_processing_neon.c",
        "dsp/alpha_processing_sse2.c", "dsp/alpha_processing_sse41.c", "dsp/cpu.c",
        "dsp/dec.c",                   "dsp/dec_clip_tables.c",        "dsp/dec_neon.c",
        "dsp/dec_sse2.c",              "dsp/dec_sse41.c",              "dsp/filters.c",
        "dsp/filters_neon.c",          "dsp/filters_sse2.c",           "dsp/lossless.c",
        "dsp/lossless_avx2.c",         "dsp/lossless_neon.c",          "dsp/lossless_sse2.c",
        "dsp/lossless_sse41.c",        "dsp/rescaler.c",               "dsp/rescaler_neon.c",
        "dsp/rescaler_sse2.c",         "dsp/upsampling.c",             "dsp/upsampling_neon.c",
        "dsp/upsampling_sse2.c",       "dsp/upsampling_sse41.c",       "dsp/yuv.c",
        "dsp/yuv_neon.c",              "dsp/yuv_sse2.c",               "dsp/yuv_sse41.c",
        "utils/bit_reader_utils.c",    "utils/color_cache_utils.c",    "utils/filters_utils.c",
        "utils/huffman_utils.c",       "utils/palette.c",              "utils/quant_levels_dec_utils.c",
        "utils/random_utils.c",        "utils/rescaler_utils.c",       "utils/thread_utils.c",
        "utils/utils.c",
    } });
    return b.addLibrary(.{ .name = "webpdecoder", .root_module = module });
}

const speaker_flags: []const []const u8 = &.{ "-fno-sanitize=all", "-DNDEBUG" };

/// libopus, and miniaudio. In the decoders, which read what others send, undefined
/// behavior stops the process in every mode. That is the helper. `speaker.c` runs in the app, which has to
/// go on, and gets only samples that were checked, so it has neither those traps nor assertions.
fn buildSound(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const opus = b.dependency("libopus", .{});
    const miniaudio = b.dependency("miniaudio", .{});
    installNotices(b, opus, "libopus", &.{ "COPYING", "LICENSE_PLEASE_READ.txt" });
    installNotices(b, miniaudio, "miniaudio", &.{"LICENSE"});
    const module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_c = .trap });
    module.addIncludePath(miniaudio.path("."));
    for ([_][]const u8{ ".", "include", "celt", "silk", "silk/float" }) |path| module.addIncludePath(opus.path(path));
    module.addCSourceFile(.{ .file = b.path("src/sound.c") });
    module.addCSourceFile(.{ .file = b.path("src/speaker.c"), .flags = speaker_flags });
    if (target.result.os.tag == .macos and !target.query.isNative()) {
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
            module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
        }
    }
    module.addCSourceFiles(.{
        .root = opus.path("."),
        .flags = &.{
            "-DOPUS_BUILD",  "-DENABLE_HARDENING",    "-DHAVE_LRINT",
            "-DHAVE_LRINTF", "-DDISABLE_DEBUG_FLOAT", if (target.result.os.tag == .windows) "-DUSE_ALLOCA" else "-DVAR_ARRAYS",
        },
        .files = &.{
            "celt/bands.c",                          "celt/celt.c",                             "celt/celt_decoder.c",
            "celt/celt_lpc.c",                       "celt/cwrs.c",                             "celt/entcode.c",
            "celt/entdec.c",                         "celt/entenc.c",                           "celt/kiss_fft.c",
            "celt/laplace.c",                        "celt/mathops.c",                          "celt/mdct.c",
            "celt/modes.c",                          "celt/pitch.c",                            "celt/quant_bands.c",
            "celt/rate.c",                           "celt/vq.c",                               "silk/bwexpander.c",
            "silk/bwexpander_32.c",                  "silk/CNG.c",                              "silk/code_signs.c",
            "silk/dec_API.c",                        "silk/decode_core.c",                      "silk/decode_frame.c",
            "silk/decode_indices.c",                 "silk/decode_parameters.c",                "silk/decode_pitch.c",
            "silk/decode_pulses.c",                  "silk/decoder_set_fs.c",                   "silk/gain_quant.c",
            "silk/init_decoder.c",                   "silk/lin2log.c",                          "silk/log2lin.c",
            "silk/LPC_analysis_filter.c",            "silk/LPC_fit.c",                          "silk/LPC_inv_pred_gain.c",
            "silk/NLSF2A.c",                         "silk/NLSF_decode.c",                      "silk/NLSF_stabilize.c",
            "silk/NLSF_unpack.c",                    "silk/pitch_est_tables.c",                 "silk/PLC.c",
            "silk/resampler.c",                      "silk/resampler_private_AR2.c",            "silk/resampler_private_down_FIR.c",
            "silk/resampler_private_IIR_FIR.c",      "silk/resampler_private_up2_HQ.c",         "silk/resampler_rom.c",
            "silk/shell_coder.c",                    "silk/sort.c",                             "silk/stereo_decode_pred.c",
            "silk/stereo_MS_to_LR.c",                "silk/sum_sqr_shift.c",                    "silk/table_LSF_cos.c",
            "silk/tables_gain.c",                    "silk/tables_LTP.c",                       "silk/tables_NLSF_CB_NB_MB.c",
            "silk/tables_NLSF_CB_WB.c",              "silk/tables_other.c",                     "silk/tables_pitch_lag.c",
            "silk/tables_pulses_per_block.c",        "src/extensions.c",                        "src/opus.c",
            "src/opus_decoder.c",
            // The encoder.
                               "celt/celt_encoder.c",                     "silk/enc_API.c",
            "silk/encode_indices.c",                 "silk/encode_pulses.c",                    "silk/interpolate.c",
            "silk/LP_variable_cutoff.c",             "silk/NSQ.c",                              "silk/NSQ_del_dec.c",
            "silk/VAD.c",                            "silk/control_audio_bandwidth.c",          "silk/quant_LTP_gains.c",
            "silk/VQ_WMat_EC.c",                     "silk/HP_variable_cutoff.c",               "silk/NLSF_encode.c",
            "silk/NLSF_VQ.c",                        "silk/NLSF_del_dec_quant.c",               "silk/process_NLSFs.c",
            "silk/stereo_LR_to_MS.c",                "silk/check_control_input.c",              "silk/control_SNR.c",
            "silk/init_encoder.c",                   "silk/control_codec.c",                    "silk/A2NLSF.c",
            "silk/ana_filt_bank_1.c",                "silk/biquad_alt.c",                       "silk/debug.c",
            "silk/inner_prod_aligned.c",             "silk/NLSF_VQ_weights_laroia.c",           "silk/resampler_down2_3.c",
            "silk/resampler_down2.c",                "silk/sigm_Q15.c",                         "silk/stereo_encode_pred.c",
            "silk/stereo_find_predictor.c",          "silk/stereo_quant_pred.c",                "silk/float/apply_sine_window_FLP.c",
            "silk/float/corrMatrix_FLP.c",           "silk/float/encode_frame_FLP.c",           "silk/float/find_LPC_FLP.c",
            "silk/float/find_LTP_FLP.c",             "silk/float/find_pitch_lags_FLP.c",        "silk/float/find_pred_coefs_FLP.c",
            "silk/float/LPC_analysis_filter_FLP.c",  "silk/float/LTP_analysis_filter_FLP.c",    "silk/float/LTP_scale_ctrl_FLP.c",
            "silk/float/noise_shape_analysis_FLP.c", "silk/float/process_gains_FLP.c",          "silk/float/regularize_correlations_FLP.c",
            "silk/float/residual_energy_FLP.c",      "silk/float/warped_autocorrelation_FLP.c", "silk/float/wrappers_FLP.c",
            "silk/float/autocorrelation_FLP.c",      "silk/float/burg_modified_FLP.c",          "silk/float/bwexpander_FLP.c",
            "silk/float/energy_FLP.c",               "silk/float/inner_product_FLP.c",          "silk/float/k2a_FLP.c",
            "silk/float/LPC_inv_pred_gain_FLP.c",    "silk/float/pitch_analysis_core_FLP.c",    "silk/float/scale_copy_vector_FLP.c",
            "silk/float/scale_vector_FLP.c",         "silk/float/schur_FLP.c",                  "silk/float/sort_FLP.c",
            "src/opus_encoder.c",                    "src/repacketizer.c",                      "src/analysis.c",
            "src/mlp.c",                             "src/mlp_data.c",
        },
    });
    return b.addLibrary(.{ .name = "sound", .root_module = module });
}

/// Licences ask to go with the binary.
fn installNotices(b: *std.Build, source: *std.Build.Dependency, name: []const u8, files: []const []const u8) void {
    for (files) |file| {
        b.getInstallStep().dependOn(&b.addInstallFile(source.path(file), b.fmt("share/licenses/{s}/{s}", .{ name, file })).step);
    }
}

/// The licenses of the crates in the two shared libraries. Null without them.
fn installRustNotices(b: *std.Build, target: std.Build.ResolvedTarget, crypto_sdk: ?*std.Build.Dependency, with_math: bool) ?*std.Build.Step {
    if (crypto_sdk == null and !with_math) return null;
    const spec = math_ffi.resolve(b.graph.host.result, target.result) orelse return null;
    const tool = b.addRunArtifact(b.addExecutable(.{ .name = "write-rust-notices", .root_module = b.createModule(.{
        .root_source_file = b.path("native/licenses/rust.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    }) }));
    tool.addArg(spec.rust_target);
    tool.addDirectoryArg2(b.path("native/licenses/texts"), .{ .make_absolute = true });
    const folder = "share/licenses/rust";
    b.getInstallStep().dependOn(&b.addInstallFile(tool.addOutputFileArg("standard-library.html"), folder ++ "/standard-library.html").step);
    const crates = [_]struct { name: []const u8, dir: ?std.Build.LazyPath }{
        .{ .name = "matrix_crypto.txt", .dir = if (crypto_sdk) |sdk| sdk.path("crypto/ffi") else null },
        .{ .name = "zatrix_math.txt", .dir = if (with_math) b.path("native/ratex") else null },
    };
    for (crates) |crate| {
        const dir = crate.dir orelse continue;
        tool.addDirectoryArg(dir);
        for ([_][]const u8{ "Cargo.toml", "Cargo.lock", "rust-toolchain.toml" }) |file| tool.addFileInput(dir.path(b, file));
        b.getInstallStep().dependOn(&b.addInstallFile(tool.addOutputFileArg(crate.name), b.fmt("{s}/{s}", .{ folder, crate.name })).step);
    }
    return &tool.step;
}

fn linkSecretStore(module: *std.Build.Module, os: std.Target.Os.Tag) void {
    switch (os) {
        .macos => {
            module.linkFramework("CoreFoundation", .{});
            module.linkFramework("Security", .{});
        },
        .windows => module.linkSystemLibrary("crypt32", .{}),
        else => {},
    }
}
