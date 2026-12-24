const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const crypto_enabled = b.option(bool, "crypto", "Enable E2EE via matrix_crypto") orelse false;
    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const sdk = b.dependency("matrix_sdk", .{ .sqlite = true, .crypto = crypto_enabled, .target = target, .optimize = optimize });
    // Zig 0.17.0 panics in Dependency.module before retrying missing lazy SDK dependencies.
    if (b.graph.needed_lazy_dependencies.count() != 0) return;
    const build_options = b.addOptions();
    build_options.addOption(bool, "crypto_enabled", crypto_enabled);
    const build_options_mod = build_options.createModule();
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "nanoui", .module = nanoui.module("nanoui") },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    linkSecretStore(module, target.result.os.tag);
    const webp = buildWebp(b, target, optimize);
    module.linkLibrary(webp);
    module.addImport("matrix", sdk.module("matrix"));
    module.addImport("matrix_sqlite", sdk.module("matrix_sqlite"));
    const crypto_lib_name: []const u8 = switch (target.result.os.tag) {
        .macos => "libmatrix_crypto.dylib",
        .windows => "matrix_crypto.dll",
        else => "libmatrix_crypto.so",
    };
    const crypto_lib: ?std.Build.LazyPath = if (crypto_enabled) blk: {
        module.addImport("matrix_crypto", sdk.module("matrix_crypto"));
        const lib = sdk.namedLazyPath("matrix_crypto_library");
        if (target.result.os.tag == .windows) {
            b.getInstallStep().dependOn(&b.addInstallBinFile(lib, crypto_lib_name).step);
        } else {
            b.getInstallStep().dependOn(&b.addInstallLibFile(lib, crypto_lib_name).step);
        }
        break :blk lib;
    } else null;
    const exe = b.addExecutable(.{ .name = "zatrix", .root_module = module });
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);
    const run = if (crypto_lib) |lib| blk: {
        const run_files = b.addWriteFiles();
        _ = run_files.addCopyFile(lib, crypto_lib_name);
        const run_bin = run_files.addCopyFile(exe.getEmittedBin(), b.fmt("zatrix{s}", .{target.result.exeFileExt()}));
        break :blk b.addRunFile(run_bin);
    } else b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open Zatrix").dependOn(&run.step);
    const check = b.step("check", "Check formatting and compile Zatrix");
    const fmt = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    check.dependOn(&fmt.step);
    check.dependOn(&exe.step);
    const tests = b.addTest(.{ .root_module = module, .filters = b.option([]const []const u8, "test-filter", "Run only these tests") orelse &.{} });
    const test_step = b.step("test", "Run headless interaction tests");
    if (crypto_lib) |lib| {
        const test_files = b.addWriteFiles();
        _ = test_files.addCopyFile(lib, crypto_lib_name);
        const test_bin = test_files.addCopyFile(tests.getEmittedBin(), b.fmt("zatrix-test{s}", .{target.result.exeFileExt()}));
        const run_tests = b.addRunFile(test_bin);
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
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "matrix", .module = sdk.module("matrix") },
            .{ .name = "matrix_sqlite", .module = sdk.module("matrix_sqlite") },
        },
    });
    linkSecretStore(probe_mod, target.result.os.tag);
    probe_mod.linkLibrary(webp);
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
                .{ .name = "build_options", .module = build_options_mod },
                .{ .name = "matrix", .module = sdk.module("matrix") },
                .{ .name = "matrix_sqlite", .module = sdk.module("matrix_sqlite") },
                .{ .name = "matrix_crypto", .module = sdk.module("matrix_crypto") },
            },
        }) });
        crypto_probe.root_module.linkLibrary(webp);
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
}

/// The decoder of libwebp. Files for other processors compile to nothing.
fn buildWebp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const source = b.dependency("libwebp", .{});
    // Its licence asks to go with the binary.
    for ([_][]const u8{ "COPYING", "PATENTS" }) |name| {
        b.getInstallStep().dependOn(&b.addInstallFile(source.path(name), b.fmt("share/licenses/libwebp/{s}", .{name})).step);
    }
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
