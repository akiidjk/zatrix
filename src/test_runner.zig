//! Runs the tests whose names contain one of the arguments, or all without any. The runner of Zig
//! filters when it compiles, so there each other filter costs a build. For `zig build test-fast`, and with
//! `--shard=i/n` for the tests in several processes, each with every n-th test.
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

/// `--test-timeout` of Zig does not reach this runner. The slowest test takes seconds.
const max_test_seconds = 5 * 60;
/// Some waits on macOS never end, and the test fails long after. By then nothing shows what they wait for.
const slow_test_seconds = 10;
/// Of `builtin.test_functions`, plus one. It changes with each test.
var running: std.atomic.Value(usize) = .init(0);

/// Ends the process when a test hangs, and names it.
fn watch(io: std.Io) void {
    var last: usize = 0;
    var seconds: usize = 0;
    while (true) {
        std.Io.sleep(io, .fromSeconds(1), .awake) catch return;
        const now = running.load(.monotonic);
        seconds = if (now == last) seconds + 1 else 0;
        last = now;
        if (now != 0 and seconds == slow_test_seconds and builtin.os.tag == .macos) sample(io, builtin.test_functions[now - 1].name);
        if (now == 0 or seconds < max_test_seconds) continue;
        print("HANGS {s} (over {d} seconds)\n", .{ builtin.test_functions[now - 1].name, max_test_seconds });
        std.process.exit(1);
    }
}

/// Prints where all threads are. The runners of GitHub need no password; elsewhere it may print nothing.
fn sample(io: std.Io, name: []const u8) void {
    print("SLOW {s} (over {d} seconds)\n", .{ name, slow_test_seconds });
    var buffer: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&buffer, "{d}", .{std.c.getpid()}) catch return;
    var child = std.process.spawn(io, .{ .argv = &.{ "sudo", "-n", "sample", pid, "1", "-file", "/dev/stderr" }, .stdin = .ignore, .stdout = .ignore }) catch return;
    _ = child.wait(io) catch {};
}

/// On macOS, Zig 0.17.1 waits for a lock while it captures a trace, and swallows a cancellation that
/// arrives then. The canceled task never hears of it, so tests fail or hang. The price is that a leak
/// shows no trace there.
const allocation_trace_frames: usize = if (builtin.os.tag == .macos) 0 else (std.heap.SafeAllocator.Options{}).stack_trace_frames;

const Shard = struct { index: usize, total: usize };

fn parseShard(arg: []const u8) !?Shard {
    const rest = std.mem.cutPrefix(u8, arg, "--shard=") orelse return null;
    const slash = std.mem.findScalar(u8, rest, '/') orelse return error.InvalidShard;
    const index = try std.fmt.parseInt(usize, rest[0..slash], 10);
    const total = try std.fmt.parseInt(usize, rest[slash + 1 ..], 10);
    if (total == 0 or index >= total) return error.InvalidShard;
    return .{ .index = index, .total = total };
}

pub fn main(init: std.process.Init) !void {
    const raw_args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    var shard: ?Shard = null;
    var filters: std.ArrayList([:0]const u8) = .empty;
    for (raw_args) |arg| {
        if (try parseShard(arg)) |parsed| {
            shard = parsed;
        } else {
            try filters.append(init.arena.allocator(), arg);
        }
    }
    const progress = std.Progress.start(init.io, .{ .root_name = "Test" });
    var matched: usize = 0;
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    (try std.Thread.spawn(.{}, watch, .{init.io})).detach();
    for (builtin.test_functions, 1..) |t, number| {
        if (!matches(t.name, filters.items)) continue;
        const idx = matched;
        matched += 1;
        if (shard) |s| if (idx % s.total != s.index) continue;
        running.store(number, .monotonic);
        const node = progress.start(t.name, 0);
        defer node.end();
        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .stack_trace_frames = allocation_trace_frames,
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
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
    if (shard) |s| {
        print("shard {d}/{d}: {d} passed, {d} skipped, {d} failed\n", .{ s.index + 1, s.total, passed, skipped, failed });
    } else {
        print("{d} passed, {d} skipped, {d} failed\n", .{ passed, skipped, failed });
    }
    // A filter with a typing error must not look like a success.
    if (matched == 0) print("no test matches\n", .{});
    if (failed > 0 or matched == 0) std.process.exit(1);
}

fn matches(name: []const u8, filters: []const [:0]const u8) bool {
    for (filters) |filter| if (std.mem.find(u8, name, filter) != null) return true;
    return filters.len == 0;
}
