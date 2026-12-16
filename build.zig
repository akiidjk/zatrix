const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "nanoui", .module = nanoui.module("nanoui") }},
    });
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
    const ci = b.step("ci", "Run all foundation checks");
    ci.dependOn(check);
    ci.dependOn(test_step);
}
