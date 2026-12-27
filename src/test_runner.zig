//! Runs the tests whose names contain one of the arguments, or all without any. The runner of Zig
//! filters when it compiles, so there each other filter costs a build. For `zig build test-fast`.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const print = std.debug.print;

pub const std_options: std.Options = .{ .logFn = log };

/// A test that logs an error fails, as with the runner of Zig.
var logged_errors: std.atomic.Value(usize) = .init(0);

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (level == .err) _ = logged_errors.fetchAdd(1, .monotonic);
    if (@backingInt(level) <= @backingInt(testing.log_level)) print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}

pub fn main(init: std.process.Init) !void {
    const filters = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    const progress = std.Progress.start(init.io, .{ .root_name = "Test" });
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    for (builtin.test_functions) |t| {
        if (!matches(t.name, filters)) continue;
        const node = progress.start(t.name, 0);
        defer node.end();
        testing.allocator_instance = .init(std.heap.page_allocator, .{ .canary = 0xc3a701ba, .check_write_after_free = true });
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.minimal.args), .environ = init.minimal.environ });
        testing.environ = init.minimal.environ;
        testing.log_level = .warn;
        logged_errors.raw = 0;
        const result = t.func();
        if (result) |_| {} else |err| if (err != error.SkipZigTest) {
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        }
        testing.io_instance.deinit();
        const leaks = testing.allocator_instance.deinit();
        const errors = logged_errors.raw;
        if (result) |_| {
            if (leaks == 0 and errors == 0) {
                passed += 1;
                continue;
            }
        } else |err| if (err == error.SkipZigTest and leaks == 0 and errors == 0) {
            skipped += 1;
            print("SKIP {s}\n", .{t.name});
            continue;
        } else print("{t}: ", .{err});
        failed += 1;
        print("FAIL {s} ({d} leaks, {d} logged errors)\n", .{ t.name, leaks, errors });
    }
    progress.end();
    print("{d} passed, {d} skipped, {d} failed\n", .{ passed, skipped, failed });
    // A filter with a typing error must not look like a success.
    if (passed + skipped + failed == 0) print("no test matches\n", .{});
    if (failed > 0 or passed + skipped == 0) std.process.exit(1);
}

fn matches(name: []const u8, filters: []const [:0]const u8) bool {
    for (filters) |filter| if (std.mem.find(u8, name, filter) != null) return true;
    return filters.len == 0;
}
