const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const sdk = b.dependency("matrix_sdk", .{ .sqlite = true, .target = target, .optimize = optimize });
    // Zig 0.17.0 panics in Dependency.module before retrying missing lazy SDK dependencies.
    if (b.graph.needed_lazy_dependencies.count() != 0) return;
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "nanoui", .module = nanoui.module("nanoui") }},
    });
    module.addImport("matrix", sdk.module("matrix"));
    module.addImport("matrix_sqlite", sdk.module("matrix_sqlite"));
    const exe = b.addExecutable(.{ .name = "zatrix", .root_module = module });
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open Zatrix").dependOn(&run.step);
    const check = b.step("check", "Check formatting and compile Zatrix");
    const fmt = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    check.dependOn(&fmt.step);
    check.dependOn(&exe.step);
    const tests = b.addTest(.{ .root_module = module });
    const test_step = b.step("test", "Run headless interaction tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const probe = b.addExecutable(.{
        .name = "zatrix-synapse",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/synapse.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "nanoui", .module = nanoui.module("nanoui") },
                .{ .name = "matrix", .module = sdk.module("matrix") },
                .{ .name = "matrix_sqlite", .module = sdk.module("matrix_sqlite") },
            },
        }),
    });
    const synapse = b.addSystemCommand(&.{"sh"});
    synapse.addFileArg(b.path("src/synapse.sh"));
    synapse.addDirectoryArg(sdk.path("infra/synapse"));
    synapse.addArtifactArg(probe);
    synapse.has_side_effects = true;
    b.step("synapse", "Exercise registration and sign-in against disposable Synapse").dependOn(&synapse.step);
    const secret_probe = b.addExecutable(.{
        .name = "zatrix-secret-store-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_store_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const secret_store_test = b.addSystemCommand(&.{"sh"});
    secret_store_test.addFileArg(b.path("src/secret_store_test.sh"));
    secret_store_test.addArtifactArg(secret_probe);
    secret_store_test.has_side_effects = true;
    b.step("test-secret-store", "Exercise live Linux Secret Service adapter in an isolated keyring").dependOn(&secret_store_test.step);
    const ci = b.step("ci", "Run all foundation checks");
    ci.dependOn(check);
    ci.dependOn(test_step);
}
