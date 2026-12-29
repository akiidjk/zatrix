//! Plays one video: a helper process decodes its pictures, and `Sound.zig` with its own helper plays
//! its sound.
//!
//! Implements `MediaPlayer.MediaBackend`. A helper that crashes, hangs or talks nonsense costs the clip
//! and nothing else. A video whose sound the system cannot decode plays in silence.
const std = @import("std");
const MediaPlayer = @import("MediaPlayer.zig");
const sandbox = @import("sandbox.zig");
const helper = @import("VideoHelper.zig");
const Kind = @import("SoundHelper.zig").Kind;
const Sound = @import("Sound.zig");
const Video = @This();
const Text = []const u8;
const MediaBackend = MediaPlayer.MediaBackend;
const Error = MediaBackend.Error;
const Io = std.Io;
const gpa = std.heap.c_allocator;
/// Wipes what it frees.
const session_gpa = @import("session.zig").zeroing_gpa;

/// Has the times that this waits for a helper too.
sound: *Sound,
/// The program to run as the helper instead of this one.
exe: ?Text = null,

/// Neither it nor the sound must move while a clip plays.
pub fn backend(self: *Video) MediaBackend {
    return .{ .ctx = self, .vtable = &.{ .open = open, .step = step, .seek = seek, .output = setOutput, .position = position, .close = close } };
}

/// The same without the sound, which stays out of reach.
pub fn silent(self: *Video) MediaBackend {
    return .{ .ctx = self, .vtable = &.{ .open = openSilent, .step = step, .seek = seek, .output = setOutput, .position = position, .close = close } };
}

/// Nobody wanted pictures for so long that the way to the one of the clock is not worth it.
const away_ms = 1000;

const Clip = struct {
    video: *Video,
    process: sandbox.Process,
    watchdog: Sound.Watchdog,
    /// Null if it plays in silence.
    sound: ?*anyopaque = null,
    pixels: std.ArrayList(u8) = .empty,
    /// Where the last picture ends, once all are here.
    end_ms: ?u64 = null,
    /// The clock of the last request for a picture.
    clock_ms: u64 = 0,
    /// Since when the helper only says that it is at work.
    busy_ms: ?i64 = null,

    fn ask(self: *Clip, request: helper.Request) !helper.Reply {
        self.watchdog.arm(self.video.sound.answer_ms);
        defer self.watchdog.disarm();
        try request.write(self.process.input());
        return .read(self.process.output());
    }

    fn greet(self: *Clip, bytes: Text) !helper.Reply {
        self.watchdog.arm(self.video.sound.open_ms);
        defer self.watchdog.disarm();
        try @import("SoundHelper.zig").writeClip(self.process.input(), bytes);
        return .read(self.process.output());
    }

    /// Null if the helper needs more time, or has no more.
    fn next(self: *Clip, want: MediaBackend.Wanted) !?MediaBackend.Frame {
        const packed_want: helper.Want = .{ .clock_ms = std.math.lossyCast(u32, want.clock_ms), .width = want.width, .height = want.height };
        const reply = try self.ask(.{ .kind = .next, .value = @bitCast(packed_want) });
        switch (reply.kind) {
            .picture => {
                self.busy_ms = null;
                self.watchdog.arm(self.video.sound.answer_ms);
                defer self.watchdog.disarm();
                var size: helper.Size = undefined;
                try sandbox.readAll(self.process.output(), std.mem.asBytes(&size));
                if (size.width == 0 or size.height == 0 or size.width > want.width or size.height > want.height) return error.Invalid;
                const pixels = @as(usize, size.width) * size.height;
                if (pixels > MediaPlayer.max_frame_pixels) return error.Invalid;
                if (self.pixels.items.len != pixels * 4) {
                    std.crypto.secureZero(u8, self.pixels.items);
                    self.pixels.clearRetainingCapacity();
                    try self.pixels.resize(session_gpa, pixels * 4);
                }
                try sandbox.readAll(self.process.output(), self.pixels.items);
                return .{ .pts_ms = reply.value, .width = size.width, .height = size.height, .bgra = self.pixels.items };
            },
            .more => {
                const now = Io.Clock.awake.now(self.video.sound.io).toMilliseconds();
                const since = self.busy_ms orelse now;
                self.busy_ms = since;
                if (now - since > self.video.sound.open_ms) return error.Invalid;
            },
            .end => self.end_ms = reply.value,
            else => return error.Invalid,
        }
        return null;
    }

    fn seekPicture(self: *Clip, ms: u64) !void {
        self.end_ms = null;
        self.busy_ms = null;
        self.clock_ms = ms;
        if ((try self.ask(.{ .kind = .seek, .value = ms })).kind != .sought) return error.Invalid;
    }

    /// The helper wipes its memory when it can read no more.
    fn endHelper(self: *Clip) void {
        self.watchdog.arm(Sound.Watchdog.grace_ms);
        self.process.closeInput(self.video.sound.io);
        var rest: [64]u8 = undefined;
        while (sandbox.readAll(self.process.output(), &rest)) |_| {} else |_| {}
        self.watchdog.stop();
        self.process.close(self.video.sound.io);
    }
};

/// Both helpers start at the same time.
const SoundOpening = struct {
    backend: MediaBackend,
    bytes: Text,
    cancel: *const MediaBackend.Cancel,
    result: Error!MediaBackend.Clip = error.Failed,

    fn run(self: *SoundOpening) void {
        self.result = self.backend.vtable.?.open(self.backend.ctx, self.bytes, self.cancel);
    }
};

fn open(ctx: ?*anyopaque, bytes: Text, cancel: *const MediaBackend.Cancel) Error!MediaBackend.Clip {
    const self: *Video = @ptrCast(@alignCast(ctx.?));
    const sounds = self.sound.backend();
    var opening: SoundOpening = .{ .backend = sounds, .bytes = bytes, .cancel = cancel };
    const thread = std.Thread.spawn(.{}, SoundOpening.run, .{&opening}) catch return error.Failed;
    const pictures = self.openPictures(bytes, cancel);
    thread.join();
    const heard: ?MediaBackend.Clip = opening.result catch null;
    errdefer if (heard) |sound| sounds.vtable.?.close(sounds.ctx, sound.handle);
    const clip, const length = try pictures;
    clip.sound = if (heard) |sound| sound.handle else null;
    const sound_ms = if (heard) |sound| sound.info.duration_ms orelse 0 else 0;
    return .{ .handle = clip, .info = .{ .has_audio = heard != null, .has_video = true, .duration_ms = if (length == 0) null else @max(length, sound_ms) } };
}

fn openSilent(ctx: ?*anyopaque, bytes: Text, cancel: *const MediaBackend.Cancel) Error!MediaBackend.Clip {
    const clip, const length = try openPictures(@ptrCast(@alignCast(ctx.?)), bytes, cancel);
    return .{ .handle = clip, .info = .{ .has_video = true, .duration_ms = if (length == 0) null else length } };
}

fn openPictures(self: *Video, bytes: Text, cancel: *const MediaBackend.Cancel) Error!struct { *Clip, u64 } {
    const io = self.sound.io;
    const clip = try gpa.create(Clip);
    errdefer gpa.destroy(clip);
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = self.exe orelse sandbox.ownPath(io, &path) catch return error.Failed;
    clip.* = .{ .video = self, .process = sandbox.Process.start(io, exe, Kind.video.flag()) catch return error.Failed, .watchdog = undefined };
    clip.watchdog = .{ .io = io, .process = &clip.process, .cancel = cancel };
    // Large pictures come faster through a large pipe. It works without one.
    if (builtin.os.tag == .linux) _ = std.os.linux.fcntl(clip.process.output(), std.os.linux.F.SETPIPE_SZ, 1 << 20);
    clip.watchdog.start() catch {
        clip.process.close(io);
        return error.Failed;
    };
    errdefer clip.endHelper();
    const reply = clip.greet(bytes) catch return error.Failed;
    return switch (reply.kind) {
        .opened => .{ clip, if (reply.value > MediaPlayer.max_duration_ms) 0 else reply.value },
        .unsupported => error.Unsupported,
        else => error.Failed,
    };
}

fn step(_: ?*anyopaque, handle: *anyopaque, want: ?MediaBackend.Wanted) Error!MediaBackend.Step {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    const sounds = clip.video.sound.backend();
    // It comes first, as a gap in it is worse than a late picture.
    const heard: MediaBackend.Step = if (clip.sound) |sound| try sounds.vtable.?.step(sounds.ctx, sound, null) else .{ .end = 0 };
    if (want) |wanted| if (clip.end_ms == null) {
        if (wanted.clock_ms > clip.clock_ms + away_ms) clip.seekPicture(wanted.clock_ms) catch return error.Failed;
        clip.clock_ms = wanted.clock_ms;
        const frame = clip.next(wanted) catch return error.Failed;
        return if (frame) |now| .{ .frame = now } else .more;
    };
    return switch (heard) {
        .end => |sound_ms| if (clip.end_ms) |ms| .{ .end = @max(ms, sound_ms) } else .idle,
        else => heard,
    };
}

fn seek(_: ?*anyopaque, handle: *anyopaque, ms: u64) Error!void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    const sounds = clip.video.sound.backend();
    if (clip.sound) |sound| try sounds.vtable.?.seek(sounds.ctx, sound, ms);
    clip.seekPicture(ms) catch return error.Failed;
}

fn setOutput(_: ?*anyopaque, handle: *anyopaque, value: MediaBackend.Output) void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    const sounds = clip.video.sound.backend();
    if (clip.sound) |sound| sounds.vtable.?.output(sounds.ctx, sound, value);
}

fn position(_: ?*anyopaque, handle: *anyopaque) u64 {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    const sounds = clip.video.sound.backend();
    return if (clip.sound) |sound| sounds.vtable.?.position(sounds.ctx, sound) else 0;
}

fn close(_: ?*anyopaque, handle: *anyopaque) void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    const sounds = clip.video.sound.backend();
    if (clip.sound) |sound| sounds.vtable.?.close(sounds.ctx, sound);
    clip.endHelper();
    std.crypto.secureZero(u8, clip.pixels.allocatedSlice());
    clip.pixels.deinit(session_gpa);
    gpa.destroy(clip);
}

const builtin = @import("builtin");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const never: MediaBackend.Cancel = .init(false);

/// The clips of the tests show the number of the picture in eight columns above, and red and blue below.
const Shown = struct { number: u8, ms: u64, width: u32, height: u32 };

const TestClip = struct {
    sound: Sound,
    video: Video,
    opened: MediaBackend.Clip,

    fn init(self: *TestClip, bytes: Text) !void {
        self.sound = try Sound.testSound();
        try self.start(bytes);
    }

    fn start(self: *TestClip, bytes: Text) !void {
        self.video = .{ .sound = &self.sound, .exe = self.sound.exe };
        self.opened = open(&self.video, bytes, &never) catch |err| {
            return if (err == error.Unsupported and !@import("build_options").require_decoders) error.SkipZigTest else err;
        };
    }

    fn deinit(self: *TestClip) void {
        close(null, self.opened.handle);
    }

    fn clip(self: *TestClip) *Clip {
        return @ptrCast(@alignCast(self.opened.handle));
    }

    /// Null at the end.
    fn next(self: *TestClip, want: MediaBackend.Wanted) !?MediaBackend.Frame {
        while (self.clip().end_ms == null) if (try self.clip().next(want)) |frame| return frame;
        return null;
    }

    fn read(self: *TestClip) !?Shown {
        const frame = try self.next(.{}) orelse return null;
        return .{ .number = numberOf(frame), .ms = frame.pts_ms, .width = frame.width, .height = frame.height };
    }
};

fn pixelOf(frame: MediaBackend.Frame, x: usize, y: usize) [4]u8 {
    return frame.bgra[(y * frame.width + x) * 4 ..][0..4].*;
}

fn numberOf(frame: MediaBackend.Frame) u8 {
    var number: u8 = 0;
    for (0..8) |bit| {
        if (pixelOf(frame, (bit * 2 + 1) * frame.width / 16, frame.height / 5)[1] > 127) number |= @as(u8, 1) << @intCast(bit);
    }
    return number;
}

fn expectColor(expected: [3]u8, frame: MediaBackend.Frame, x: usize, y: usize) !void {
    const got = pixelOf(frame, x, y);
    errdefer std.debug.print("blue, green, red {any} at {d},{d}\n", .{ got, x, y });
    for (expected, got[0..3]) |a, b| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(a)), @as(f32, @floatFromInt(b)), 8);
    try expectEqual(255, got[3]);
}

const red: [3]u8 = .{ 0, 0, 255 };
const blue: [3]u8 = .{ 255, 0, 0 };

/// Whether the system can have a decoder for it. WebM files play only on Linux, and HEVC not on Windows.
fn plays(bytes: Text) bool {
    return switch (builtin.os.tag) {
        .linux => true,
        .windows => !std.mem.startsWith(u8, bytes, "\x1a\x45") and std.mem.find(u8, bytes, "hvcC") == null,
        else => !std.mem.startsWith(u8, bytes, "\x1a\x45"),
    };
}

/// When fragments.mp4 begins, as a file without an index at the front cannot hide the time of its B-frames.
const late_start = 120;

/// Of the pictures in fragments.mp4, which leave out some.
fn isKept(number: usize) bool {
    return number % 5 != 2;
}

test "every picture comes once, in order, at its time and in its colours" {
    for ([_]struct { name: Text, bytes: Text, count: usize, size: [2]u32 = .{ 128, 96 }, uneven: bool = false, has_audio: bool = false }{
        .{ .name = "H.264", .bytes = @embedFile("testdata/count.mp4"), .count = 75, .has_audio = true },
        .{ .name = "fragments", .bytes = @embedFile("testdata/fragments.mp4"), .count = 75, .uneven = true },
        .{ .name = "VP9", .bytes = @embedFile("testdata/odd.webm"), .count = 25, .size = .{ 63, 47 }, .has_audio = true },
        .{ .name = "HEVC", .bytes = @embedFile("testdata/hevc.mp4"), .count = 10 },
        .{ .name = "AV1", .bytes = @embedFile("testdata/av1.webm"), .count = 10, .size = .{ 64, 48 } },
        .{ .name = "full range", .bytes = @embedFile("testdata/full601.mp4"), .count = 5 },
        .{ .name = "BT.709, wide pixels", .bytes = @embedFile("testdata/wide709.mp4"), .count = 5, .size = .{ 256, 96 } },
    }) |case| {
        if (!plays(case.bytes)) continue;
        errdefer std.debug.print("{s}\n", .{case.name});
        var t: TestClip = undefined;
        try t.init(case.bytes);
        defer t.deinit();
        try expectEqual(case.has_audio, t.opened.info.has_audio);
        const begin: usize = if (case.uneven) late_start else 0;
        for (0..case.count) |number| {
            if (case.uneven and !isKept(number)) continue;
            errdefer std.debug.print("picture {d}\n", .{number});
            const frame = try t.next(.{}) orelse return error.TooFew;
            try expectEqual(number, numberOf(frame));
            try expectEqual(begin + number * 40, frame.pts_ms);
            try expectEqual(case.size, [2]u32{ frame.width, frame.height });
            try expectColor(red, frame, frame.width / 4, frame.height * 3 / 4);
            try expectColor(blue, frame, frame.width * 3 / 4, frame.height * 3 / 4);
        }
        try expectEqual(null, try t.next(.{}));
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(begin + case.count * 40)), @as(f32, @floatFromInt(t.clip().end_ms.?)), 1);
        const longest = if (case.size[0] == 63) 2000 else begin + case.count * 40;
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(longest)), @as(f32, @floatFromInt(t.opened.info.duration_ms.?)), 45);
    }
    try Sound.expectNoHelper();
}

test "a jump shows the picture of its time and goes on from there" {
    var random: std.Random.DefaultPrng = .init(3);
    for ([_]struct { name: Text, bytes: Text, count: usize, uneven: bool = false }{
        .{ .name = "H.264", .bytes = @embedFile("testdata/count.mp4"), .count = 75 },
        .{ .name = "fragments", .bytes = @embedFile("testdata/fragments.mp4"), .count = 75, .uneven = true },
        .{ .name = "VP9", .bytes = @embedFile("testdata/odd.webm"), .count = 25 },
        .{ .name = "HEVC", .bytes = @embedFile("testdata/hevc.mp4"), .count = 10 },
    }) |case| {
        if (!plays(case.bytes)) continue;
        errdefer std.debug.print("{s}\n", .{case.name});
        var t: TestClip = undefined;
        try t.init(case.bytes);
        defer t.deinit();
        const begin: usize = if (case.uneven) late_start else 0;
        const length = begin + case.count * 40;
        for (0..40) |round| {
            const ms = switch (round) {
                0 => length - 1,
                1 => 0,
                2 => length * 2,
                3 => 39,
                4 => 40,
                else => random.random().uintLessThan(usize, length),
            };
            errdefer std.debug.print("to {d}\n", .{ms});
            try seek(null, t.opened.handle, ms);
            var number = @min((ms -| begin) / 40, case.count - 1);
            if (case.uneven and !isKept(number)) number -= 1;
            // Some more, to see that nothing is left out or comes twice.
            for (0..3) |_| {
                if (number >= case.count) {
                    try expectEqual(null, try t.read());
                    break;
                }
                const got = try t.read() orelse return error.TooFew;
                try expectEqual(number, got.number);
                try expectEqual(begin + number * 40, got.ms);
                number += 1;
                if (case.uneven and !isKept(number)) number += 1;
            }
        }
        // Several in a row, of which only the last counts.
        for ([_]usize{ 5, 200, 90, 240 }) |ms| try seek(null, t.opened.handle, ms);
        const got = try t.read() orelse return error.TooFew;
        try expectEqual((240 - begin) / 40, got.number);
    }
}

test "after a while in which nobody asked, the picture of the clock comes and not the next key frame" {
    var t: TestClip = undefined;
    try t.init(@embedFile("testdata/count.mp4"));
    defer t.deinit();
    t.sound.answer_ms = 5000;
    const first = while (true) switch (try step(null, t.opened.handle, .{})) {
        .frame => |frame| break frame,
        else => {},
    };
    try expectEqual(0, numberOf(first));
    const later = while (true) switch (try step(null, t.opened.handle, .{ .clock_ms = 1720 })) {
        .frame => |frame| break frame,
        else => {},
    };
    try expectEqual(43, numberOf(later));
}

test "a video from a phone held upright stands upright" {
    const upright = [_][9]i32{
        .{ 1, 0, 0, 0, 1, 0, 0, 0, 0 },
        .{ 0, 1, 0, -1, 0, 0, 96, 0, 0 },
        .{ -1, 0, 0, 0, -1, 0, 128, 96, 0 },
        .{ 0, -1, 0, 1, 0, 0, 0, 128, 0 },
    };
    for (upright, 0..) |matrix, quarters| {
        errdefer std.debug.print("{d} quarters\n", .{quarters});
        var file = @embedFile("testdata/count.mp4").*;
        // How the first track is turned, which is the video.
        const header = std.mem.find(u8, &file, "tkhd").? + 4 + 40;
        for (matrix, 0..) |value, i| {
            const shift: u5 = if (i == 8) 30 else 16;
            std.mem.writeInt(i32, file[header + i * 4 ..][0..4], if (i == 8) 1 << 30 else value << shift, .big);
        }
        var t: TestClip = undefined;
        try t.init(&file);
        defer t.deinit();
        const frame = try t.next(.{}) orelse return error.TooFew;
        try expectEqual(if (quarters % 2 == 0) [2]u32{ 128, 96 } else [2]u32{ 96, 128 }, [2]u32{ frame.width, frame.height });
        // Red was below on the left.
        const at: [2][2]usize = switch (quarters) {
            0 => .{ .{ 32, 72 }, .{ 96, 72 } },
            1 => .{ .{ 24, 32 }, .{ 24, 96 } },
            2 => .{ .{ 96, 24 }, .{ 32, 24 } },
            else => .{ .{ 72, 96 }, .{ 72, 32 } },
        };
        try expectColor(red, frame, at[0][0], at[0][1]);
        try expectColor(blue, frame, at[1][0], at[1][1]);
    }
}

test "a picture is no larger than what it is for, and keeps its proportions" {
    var t: TestClip = undefined;
    try t.init(@embedFile("testdata/count.mp4"));
    defer t.deinit();
    for ([_][4]u16{ .{ 32, 1000, 32, 24 }, .{ 1000, 12, 16, 12 }, .{ 50, 50, 50, 37 }, .{ 1920, 1920, 128, 96 }, .{ 1, 1, 1, 1 }, .{ 40, 30, 40, 30 } }) |size| {
        const frame = try t.next(.{ .width = size[0], .height = size[1] }) orelse return error.TooFew;
        try expectEqual([2]u32{ size[2], size[3] }, [2]u32{ frame.width, frame.height });
        if (frame.width < 16) continue;
        try expectColor(red, frame, frame.width / 4, frame.height * 3 / 4);
        try expectColor(blue, frame, frame.width * 3 / 4, frame.height * 3 / 4);
    }
}

test "a video may change its size on the way" {
    if (!plays(@embedFile("testdata/resized.webm"))) return;
    var t: TestClip = undefined;
    try t.init(@embedFile("testdata/resized.webm"));
    defer t.deinit();
    for (0..20) |index| {
        errdefer std.debug.print("picture {d}\n", .{index});
        const got = try t.read() orelse return error.TooFew;
        try expectEqual(index % 10, got.number);
        try expectEqual(if (index < 10) [2]u32{ 64, 48 } else [2]u32{ 32, 64 }, [2]u32{ got.width, got.height });
    }
    try expectEqual(null, try t.read());
}

test "a picture that is late makes room for one that is not" {
    var t: TestClip = undefined;
    try t.init(@embedFile("testdata/count.mp4"));
    defer t.deinit();
    try expectEqual(0, (try t.read()).?.number);
    // Less than a key frame behind, it decodes all and shows few.
    var shown: usize = 0;
    while (try t.next(.{ .clock_ms = 900 })) |frame| {
        shown += 1;
        if (frame.pts_ms >= 820) break;
    }
    try expect(shown <= 9);
    // Far behind, it goes on with the next key frame that is not over. A decoder can take so many packets
    // ahead before its first picture that it is not far behind, which depends on its threads.
    for (0..10) |_| {
        try seek(null, t.opened.handle, 0);
        try expectEqual(0, (try t.read()).?.number);
        const first = while (try t.next(.{ .clock_ms = 2300 })) |frame| {
            try expectEqual(numberOf(frame), frame.pts_ms / 40);
            if (frame.pts_ms >= 2220) break numberOf(frame);
        } else return error.TooFew;
        if (first == 60) break;
    } else return error.NoJump;
    // Without another key frame, what is left out still has its time.
    try seek(null, t.opened.handle, 2600);
    try expectEqual(65, (try t.read()).?.number);
    while (try t.next(.{ .clock_ms = 60_000 })) |_| {}
    try expectEqual(3000, t.clip().end_ms.?);
}

test "colours that would come out wrong are refused" {
    for ([_]Text{ @embedFile("testdata/ten.mp4"), @embedFile("testdata/pq.mp4") }) |bytes| {
        var sound = try Sound.testSound();
        var video: Video = .{ .sound = &sound, .exe = sound.exe };
        try testing.expectError(error.Unsupported, open(&video, bytes, &never));
    }
    // It has no picture, or is no clip.
    for ([_]Text{ @embedFile("testdata/tone.m4a"), @embedFile("testdata/mono.ogg"), "clip", "\x1a\x45\xdf\xa3" }) |bytes| {
        var sound = try Sound.testSound();
        var video: Video = .{ .sound = &sound, .exe = sound.exe };
        try testing.expectError(error.Unsupported, open(&video, bytes, &never));
    }
    try Sound.expectNoHelper();
}

test "a video that points to another file shows only itself" {
    const file = try Sound.pointElsewhere(@embedFile("testdata/count.mp4"), "file:///etc/passwd");
    defer testing.allocator.free(file);
    var t: TestClip = undefined;
    t.init(file) catch |err| return if (err == error.Unsupported) {} else err;
    defer t.deinit();
    // The demuxer may ignore the location. What it plays then is the clip itself.
    try expectEqual(0, (try t.read()).?.number);
    try expectEqual(1, (try t.read()).?.number);
}

test "the helper for pictures has a sandbox" {
    if (builtin.os.tag != .linux) return;
    var t: TestClip = undefined;
    try t.init(@embedFile("testdata/count.mp4"));
    defer t.deinit();
    try Sound.expectSandbox(&t.clip().process);
}

const Player = struct {
    sound: Sound,
    video: Video,
    player: MediaPlayer,

    fn start(self: *Player, bytes: Text) !void {
        self.sound = try Sound.testSound();
        self.video = .{ .sound = &self.sound, .exe = self.sound.exe };
        self.player = .{ .io = testing.io, .backend = self.video.backend() };
        errdefer self.player.deinit();
        self.player.request(1);
        var arena: std.heap.ArenaAllocator = .init(session_gpa);
        errdefer arena.deinit();
        self.player.load(1, arena, try arena.allocator().dupe(u8, bytes));
        for (0..4000) |_| switch (self.update().state) {
            .loading => try Io.sleep(testing.io, .fromMilliseconds(5), .awake),
            .unsupported => return if (@import("build_options").require_decoders) error.Unsupported else error.SkipZigTest,
            else => return,
        };
        return error.Timeout;
    }

    fn update(self: *Player) MediaPlayer.Snapshot {
        self.player.update(@intCast(Io.Clock.awake.now(testing.io).nanoseconds), true, true);
        return self.player.snapshot(1);
    }
};

test "pictures follow the clock to the end, with sound that is shorter, longer or missing" {
    for ([_]struct { name: Text, bytes: Text, last: u8, ms: u64, begin: u64 = 0 }{
        .{ .name = "shorter", .bytes = @embedFile("testdata/count.mp4"), .last = 74, .ms = 3000 },
        .{ .name = "longer", .bytes = @embedFile("testdata/odd.webm"), .last = 24, .ms = 2000 },
        .{ .name = "missing", .bytes = @embedFile("testdata/fragments.mp4"), .last = 74, .ms = 3120, .begin = late_start },
    }) |case| {
        if (!plays(case.bytes)) continue;
        errdefer std.debug.print("{s}\n", .{case.name});
        var p: Player = undefined;
        try p.start(case.bytes);
        defer p.player.deinit();
        const begin = Io.Clock.awake.now(testing.io);
        var seen: usize = 0;
        var last: ?u8 = null;
        const end = for (0..4000) |_| {
            const now = p.update();
            if (now.frame) |frame| {
                const number = numberOf(.{ .pts_ms = 0, .width = frame.width, .height = frame.height, .bgra = frame.bgra });
                if (number != last) {
                    seen += 1;
                    try expect(last == null or number > last.?);
                    // Never early, but for the first one.
                    try expect(last == null or case.begin + @as(u64, number) * 40 <= now.position_ms);
                }
                last = number;
            }
            if (now.state == .ended) break now;
            try expect(now.state == .playing);
            try Io.sleep(testing.io, .fromMilliseconds(4), .awake);
        } else return error.Timeout;
        try expectEqual(case.last, last);
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(case.ms)), @as(f32, @floatFromInt(end.position_ms)), 45);
        const took = begin.untilNow(testing.io, .awake).toMilliseconds();
        errdefer std.debug.print("{d} pictures in {d} ms\n", .{ seen, took });
        try expect(took + 300 >= case.ms);
        // A busy machine may leave some out.
        try expect(seen >= 5);
    }
    try Sound.expectNoHelper();
}

test "while paused, a jump shows its picture" {
    var p: Player = undefined;
    try p.start(@embedFile("testdata/count.mp4"));
    defer p.player.deinit();
    p.player.setPlaying(false);
    for ([_]u64{ 1000, 200, 2990, 520 }) |ms| {
        // Only the last one counts.
        for ([_]u64{ 2500, 40, ms }) |to| p.player.seek(to);
        const number = for (0..2000) |_| {
            const now = p.update();
            try expectEqual(ms, now.position_ms);
            if (now.frame) |frame| {
                const number = numberOf(.{ .pts_ms = 0, .width = frame.width, .height = frame.height, .bgra = frame.bgra });
                if (number == ms / 40) break number;
            }
            try Io.sleep(testing.io, .fromMilliseconds(2), .awake);
        } else return error.Timeout;
        try expectEqual(ms / 40, number);
    }
}

test "a bad helper for pictures costs the clip and little time" {
    if (builtin.os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // One that ends before it has the clip, 8 bytes of length and 4 more, fails too early.
    const opened = "head -c 12 >/dev/null\nprintf '\\1\\100\\0\\0\\0\\0\\0\\0\\0'\n";
    const picture = opened ++ "printf '\\3\\0\\0\\0\\0\\0\\0\\0\\0'\n";
    for ([_]struct { opens: bool = true, script: Text }{
        .{ .opens = false, .script = "exit 0" },
        .{ .opens = false, .script = "exec sleep 60" },
        .{ .opens = false, .script = "printf '\\3\\0\\0\\0\\0\\0\\0\\0\\0'; exec sleep 60" },
        .{ .script = opened ++ "exec sleep 60" },
        .{ .script = opened ++ "kill -SEGV $$" },
        .{ .script = opened ++ "while :; do echo nonsense; done" },
        // An answer to another request, and one that never comes to an end.
        .{ .script = opened ++ "printf '\\6\\0\\0\\0\\0\\0\\0\\0\\0'; exec sleep 60" },
        .{ .script = opened ++ "while :; do printf '\\4\\0\\0\\0\\0\\0\\0\\0\\0'; done" },
        // Pictures without a side, larger than asked for, larger than any, and with less than they said.
        .{ .script = picture ++ "printf '\\0\\0\\0\\0\\1\\0\\0\\0'; exec cat /dev/zero" },
        .{ .script = picture ++ "printf '\\201\\7\\0\\0\\1\\0\\0\\0'; exec cat /dev/zero" },
        .{ .script = picture ++ "printf '\\200\\7\\0\\0\\200\\7\\0\\0'; exec cat /dev/zero" },
        .{ .script = picture ++ "printf '\\377\\377\\377\\377\\377\\377\\377\\377'; exec cat /dev/zero" },
        .{ .script = picture ++ "printf '\\2\\0\\0\\0\\2\\0\\0\\0half'; exec sleep 60" },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var name: [8]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "{d}", .{index});
        var script: [512]u8 = undefined;
        // Its sound fails, which is no reason not to show the pictures.
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = try std.fmt.bufPrint(&script, "#!/bin/sh\n[ $1 = --decode-system-video ] || exit\n{s}\n", .{case.script}), .flags = .{ .permissions = .executable_file } });
        var path: [128]u8 = undefined;
        var sound = try Sound.testSound();
        sound.exe = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, file });
        sound.open_ms = if (case.opens) 1000 else 100;
        sound.answer_ms = 100;
        var video: Video = .{ .sound = &sound, .exe = sound.exe };
        const begin = Io.Clock.awake.now(testing.io);
        if (case.opens) {
            const clip = try open(&video, "clip", &never);
            defer close(null, clip.handle);
            try expect(!clip.info.has_audio);
            while (true) _ = step(null, clip.handle, .{}) catch |err| {
                try expectEqual(error.Failed, err);
                break;
            };
        } else try testing.expectError(error.Failed, open(&video, "clip", &never));
        try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 4000);
        try Sound.expectNoHelper();
    }
}

test "a video that is no longer wanted does not wait for its helper" {
    if (builtin.os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "helper", .data = "#!/bin/sh\ntrap '' TERM\nexec sleep 60\n", .flags = .{ .permissions = .executable_file } });
    var path: [128]u8 = undefined;
    var sound = try Sound.testSound();
    sound.exe = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/helper", .{&tmp.sub_path});
    var video: Video = .{ .sound = &sound, .exe = sound.exe };
    const canceled: MediaBackend.Cancel = .init(true);
    const begin = Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Failed, open(&video, "clip", &canceled));
    try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 2000);
    try Sound.expectNoHelper();
}

test "a damaged video ends no helper before its time" {
    // Always the same files, as the decoders are not ours.
    var random: std.Random.DefaultPrng = .init(11);
    const r = random.random();
    for ([_]Text{ @embedFile("testdata/count.mp4"), @embedFile("testdata/odd.webm"), @embedFile("testdata/fragments.mp4"), @embedFile("testdata/hevc.mp4") }) |source| {
        if (!plays(source)) continue;
        var whole: TestClip = undefined;
        try whole.init(source);
        whole.deinit();
        for (0..@max(1, @import("build_options").fuzz_rounds / 40)) |round| {
            errdefer std.debug.print("{d} bytes, round {d}\n", .{ source.len, round });
            const file = try testing.allocator.dupe(u8, source);
            defer testing.allocator.free(file);
            // Its beginning or end describes the rest.
            for (0..r.intRangeAtMost(usize, 1, 12)) |_| {
                const near = r.uintLessThan(usize, @min(1500, file.len));
                const at = switch (r.uintLessThan(u8, 3)) {
                    0 => near,
                    1 => file.len - 1 - near,
                    else => r.uintLessThan(usize, file.len),
                };
                if (at >= 12) file[at] = if (r.boolean()) r.int(u8) else file[at] ^ @as(u8, 1) << r.int(u3);
            }
            const bytes = file[0..if (r.uintLessThan(u8, 4) > 0) file.len else r.intRangeAtMost(usize, 12, file.len)];
            var t: TestClip = undefined;
            t.sound = try Sound.testSound();
            t.video = .{ .sound = &t.sound, .exe = t.sound.exe };
            t.opened = open(&t.video, bytes, &never) catch |err| {
                try expectEqual(error.Unsupported, err);
                continue;
            };
            defer t.deinit();
            for (0..30) |_| if (try t.next(.{}) == null) break;
            try seek(null, t.opened.handle, r.uintLessThan(u64, 4000));
            _ = try t.next(.{});
        }
    }
    try Sound.expectNoHelper();
}
