//! A picture of a video, for its place in the conversation and for others to see before they load it.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const MediaPlayer = @import("MediaPlayer.zig");
const Sound = @import("Sound.zig");
const Video = @import("Video.zig");
const Cover = @This();
const Text = []const u8;
const MediaBackend = MediaPlayer.MediaBackend;

/// Owned by the caller of `make`, and not larger than `box`.
png: []u8,
/// Of the video. One that is larger than `MediaBackend.Wanted` counts as scaled down to it.
width: u32,
height: u32,
duration_ms: ?u64,

/// The PNG goes out with the video, so it stays small.
const box: MediaBackend.Wanted = .{ .width = 640, .height = 480 };

/// Decodes in a helper process, and blocks until that is done or soon after `cancel` is set.
pub fn make(gpa: std.mem.Allocator, io: std.Io, bytes: Text, cancel: *const MediaBackend.Cancel) MediaBackend.Error!Cover {
    var sound: Sound = .{ .io = io, .output = .silent, .exe = if (builtin.is_test) Sound.test_helper orelse return error.Unsupported else null };
    var video: Video = .{ .sound = &sound, .exe = sound.exe };
    const backend = video.silent();
    const calls = backend.vtable.?;
    const clip = try calls.open(backend.ctx, bytes, cancel);
    defer calls.close(backend.ctx, clip.handle);
    const full = try next(backend, clip.handle, .{});
    const width, const height = .{ full.width, full.height };
    // Many begin in black.
    var want = box;
    want.clock_ms = if (clip.info.duration_ms) |ms| @min(ms / 3, 1000) else 0;
    try calls.seek(backend.ctx, clip.handle, want.clock_ms);
    const frame = try next(backend, clip.handle, want);
    return .{
        .png = ui.png.encode(gpa, .{ .bytes = @constCast(frame.bgra), .width = frame.width, .height = frame.height }) catch return error.Failed,
        .width = width,
        .height = height,
        .duration_ms = clip.info.duration_ms,
    };
}

fn next(backend: MediaBackend, handle: *anyopaque, want: MediaBackend.Wanted) MediaBackend.Error!MediaBackend.Frame {
    while (true) switch (try backend.vtable.?.step(backend.ctx, handle, want)) {
        .frame => |frame| return frame,
        .more => {},
        .idle, .end => return error.Failed,
    };
}

const never: MediaBackend.Cancel = .init(false);

test "a cover shows a later picture of the video, with its size and length" {
    _ = try Sound.testSound();
    const z = @import("session.zig").zeroing_gpa;
    const cover = make(z, std.testing.io, @embedFile("testdata/count.mp4"), &never) catch |err| {
        return if (err == error.Unsupported and !@import("build_options").require_decoders) error.SkipZigTest else err;
    };
    defer z.free(cover.png);
    try std.testing.expectEqual([2]u32{ 128, 96 }, .{ cover.width, cover.height });
    try std.testing.expectApproxEqAbs(@as(f32, 3000), @as(f32, @floatFromInt(cover.duration_ms.?)), 45);
    const picture = try ui.decodeImage(std.testing.allocator, cover.png, 1024);
    defer std.testing.allocator.free(picture.bgra);
    try std.testing.expectEqual([2]u32{ 128, 96 }, .{ picture.w, picture.h });
    // The pictures have their number in eight columns above.
    var number: u8 = 0;
    for (0..8) |bit| {
        if (picture.bgra[(96 / 5 * 128 + (bit * 2 + 1) * 8) * 4 + 1] > 127) number |= @as(u8, 1) << @intCast(bit);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 25), @as(f32, @floatFromInt(number)), 1);
    try std.testing.expect(if (make(z, std.testing.io, "no video", &never)) |_| false else |_| true);
    try Sound.expectNoHelper();
}
