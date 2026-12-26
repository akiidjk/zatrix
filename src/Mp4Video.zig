//! The pictures of an MP4 file, with a decoder of macOS or Windows that takes one packet at a time. In
//! the helper of `VideoHelper.zig` only, with the same contract as `SystemVideo.zig` for Linux.
const std = @import("std");
const builtin = @import("builtin");
const MediaPlayer = @import("MediaPlayer.zig");
const Mp4 = @import("Mp4.zig");
const SystemVideo = @import("SystemVideo.zig");
const yuv = @import("yuv.zig");
const Mp4Video = @This();
const Text = []const u8;
const Want = SystemVideo.Want;
const Answer = SystemVideo.Answer;
const gpa = std.heap.c_allocator;
const ns_per_ms = std.time.ns_per_ms;

const Decoder = switch (builtin.os.tag) {
    .macos => @import("VideoToolbox.zig").Video,
    .windows => @import("MediaFoundation.zig").Video,
    else => Fake,
};

/// Then the rest of the file is no better.
pub const max_failed = 100;

/// Of decoded pictures. No codec here has more that wait for an earlier one.
const max_waiting = 17;

/// The time that goes through the decoder counts 100 ns, as both systems can.
pub const ns_per_tick = 100;

/// Decoded pictures, by time. Whoever decodes adds to them in any order.
pub const Pictures = struct {
    const Frame = struct { ticks: i64, picture: yuv.Picture, bytes: []u8 };

    list: std.ArrayList(Frame) = .empty,

    /// Copies a picture with four pixels to a pair of chroma samples. False if it makes no sense.
    pub fn add(self: *Pictures, ticks: i64, width: usize, height: usize, planes: [3]Text, strides: [3]usize) bool {
        if (width == 0 or height == 0 or width > yuv.max_side or height > yuv.max_side or width * height > SystemVideo.max_stored_pixels) return false;
        const widths = [3]usize{ width, (width + 1) / 2, (width + 1) / 2 };
        const heights = [3]usize{ height, (height + 1) / 2, (height + 1) / 2 };
        var size: usize = 0;
        for (planes, strides, widths, heights) |plane, stride, w, h| {
            if (stride < w or stride > 1 << 16 or plane.len < stride * (h - 1) + w) return false;
            size += w * h;
        }
        const bytes = gpa.alloc(u8, size) catch return false;
        var picture: yuv.Picture = .{ .planes = undefined, .strides = widths, .width = width, .height = height };
        var at: usize = 0;
        for (&picture.planes, planes, strides, widths, heights) |*to, plane, stride, w, h| {
            const from = at;
            for (0..h) |y| {
                @memcpy(bytes[at..][0..w], plane[y * stride ..][0..w]);
                at += w;
            }
            to.* = bytes[from..at];
        }
        var place = self.list.items.len;
        while (place > 0 and self.list.items[place - 1].ticks > ticks) place -= 1;
        self.list.insert(gpa, place, .{ .ticks = ticks, .picture = picture, .bytes = bytes }) catch {
            free(bytes);
            return false;
        };
        return true;
    }

    fn free(bytes: []u8) void {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }

    fn clear(self: *Pictures) void {
        for (self.list.items) |frame| free(frame.bytes);
        self.list.clearRetainingCapacity();
    }

    pub fn deinit(self: *Pictures) void {
        self.clear();
        self.list.deinit(gpa);
    }
};

var instance: Mp4Video = undefined;

decoder: Decoder,
arena: std.heap.ArenaAllocator = .init(gpa),
clip: Mp4 = undefined,
track: *Mp4.Track = undefined,
/// The next packet for the decoder.
at: usize = 0,
decoded: Pictures = .{},
/// The decoder gets nothing more.
drained: bool = false,
/// Packets in a row that it did not take.
failed: usize = 0,
/// After a seek, the time whose picture is wanted, and the last one before it so far.
target: ?u64 = null,
held: ?Pictures.Frame = null,
clock_ms: u64 = 0,
to_key: bool = false,
skipped: usize = 0,
converter: yuv.Converter = .{ .gpa = gpa },
out: std.ArrayList(u8) = .empty,

/// Null if the system has no decoder. For the start of the helper.
pub fn load() ?*Mp4Video {
    instance = .{ .decoder = Decoder.load() orelse return null };
    return &instance;
}

/// `bytes` have to stay as long as the helper.
pub fn open(video: *Mp4Video, bytes: Text) error{Unsupported}!*Mp4Video {
    video.clip = Mp4.open(video.arena.allocator(), bytes) catch return error.Unsupported;
    video.track = if (video.clip.video) |*track| track else return error.Unsupported;
    if (@as(u64, video.track.width) * video.track.height > SystemVideo.max_stored_pixels) return error.Unsupported;
    try video.decoder.open(video.track);
    while (video.ready() == null) if (!video.advance()) return error.Unsupported;
    return video;
}

/// Wipes what it decoded. The copies inside the decoder go with the process.
pub fn close(video: *Mp4Video) void {
    video.hold(null);
    video.decoded.deinit();
    video.converter.deinit();
    std.crypto.secureZero(u8, video.out.allocatedSlice());
    video.out.deinit(gpa);
    video.arena.deinit();
}

pub fn length(video: *const Mp4Video) u64 {
    return video.track.length() / ns_per_ms;
}

/// The next picture is then the one that shows at `ms`, not the key frame before it.
pub fn seek(video: *Mp4Video, ms: u64) void {
    const to: u64 = @min(ms, video.length(), MediaPlayer.max_duration_ms);
    video.decoder.flush();
    video.decoded.clear();
    video.hold(null);
    // To the end of the millisecond, as the times of pictures are cut to whole ones.
    video.at = video.track.keyBefore(@intCast((to + 1) * ns_per_ms - 1));
    video.target = to;
    video.clock_ms = to;
    video.drained = false;
    video.to_key = false;
    video.skipped = 0;
}

fn hold(video: *Mp4Video, picture: ?Pictures.Frame) void {
    if (video.held) |old| Pictures.free(old.bytes);
    video.held = picture;
}

fn ticksOf(video: *const Mp4Video, pts: i64) i64 {
    return @divFloor(video.track.signedNs(pts), ns_per_tick);
}

/// The time of the first picture, once no packet can bring an earlier one. Leaves out what the file hides.
fn ready(video: *Mp4Video) ?u64 {
    while (video.decoded.list.items.len > 0) {
        const ticks = video.decoded.list.items[0].ticks;
        const samples = video.track.samples.items;
        if (!video.drained and video.decoded.list.items.len < max_waiting and (video.at >= samples.len or ticks >= video.ticksOf(samples[video.at].rest))) return null;
        const end = if (video.track.stop == std.math.maxInt(i64)) std.math.maxInt(i64) else video.ticksOf(video.track.stop);
        if (ticks >= video.ticksOf(video.track.start) and ticks < end) return @as(u64, @intCast(@max(0, ticks))) * ns_per_tick / ns_per_ms;
        Pictures.free(video.decoded.list.orderedRemove(0).bytes);
    }
    return null;
}

/// The picture stays until the next call.
pub fn next(video: *Mp4Video, want: Want) Answer {
    const start = now();
    video.clock_ms = want.clock_ms;
    while (true) {
        while (video.ready()) |ms| {
            if (video.target) |target| {
                if (ms <= target) {
                    video.hold(video.decoded.list.orderedRemove(0));
                    continue;
                }
                video.target = null;
                if (video.held != null) return video.show(want);
            }
            video.hold(video.decoded.list.orderedRemove(0));
            if (ms + SystemVideo.late_ms < want.clock_ms and video.skipped < SystemVideo.max_skipped) {
                video.skipped += 1;
                continue;
            }
            return video.show(want);
        }
        if (now() - start > SystemVideo.slice_ns) return .more;
        if (video.advance()) continue;
        // Nothing comes after it.
        if (video.target != null and video.held != null) {
            video.target = null;
            return video.show(want);
        }
        return .{ .end = video.length() };
    }
}

/// One packet for the decoder. False at the end.
fn advance(video: *Mp4Video) bool {
    if (video.drained) return false;
    const samples = video.track.samples.items;
    if (video.at < samples.len) {
        const sample = samples[video.at];
        video.at += 1;
        if (video.isLost(sample)) return true;
        video.failed = if (video.decoder.give(&video.decoded, video.clip.packet(sample), video.ticksOf(sample.pts))) 0 else video.failed + 1;
        if (video.failed < max_failed) return true;
    }
    video.decoder.drain(&video.decoded);
    video.drained = true;
    return true;
}

/// Whether to leave a packet out, as the decoder is far behind the clock.
fn isLost(video: *Mp4Video, sample: Mp4.Sample) bool {
    if (video.target != null) return false;
    const ms = (video.track.nsOf(sample.pts) orelse return video.to_key) / ns_per_ms;
    if (sample.key) {
        if (ms + SystemVideo.late_ms >= video.clock_ms) video.to_key = false;
    } else if (ms + SystemVideo.lost_ms < video.clock_ms) video.to_key = true;
    return video.to_key;
}

fn now() i128 {
    if (builtin.os.tag == .windows) {
        const ntdll = std.os.windows.ntdll;
        var count: i64 = 0;
        var frequency: i64 = 1;
        _ = ntdll.RtlQueryPerformanceCounter(&count);
        _ = ntdll.RtlQueryPerformanceFrequency(&frequency);
        return @divFloor(@as(i128, count) * std.time.ns_per_s, frequency);
    }
    var time: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &time);
    return @as(i128, time.sec) * std.time.ns_per_s + time.nsec;
}

/// Converts the picture that is held.
fn show(video: *Mp4Video, want: Want) Answer {
    video.skipped = 0;
    defer video.hold(null);
    const frame = video.held.?;
    const failed: Answer = .{ .end = video.length() };
    const track = video.track;
    const size = SystemVideo.fit(.{ .width = frame.picture.width, .height = frame.picture.height, .aspect = track.aspect, .colors = track.colors }, track.orientation, want);
    video.out.clearRetainingCapacity();
    const out = video.out.addManyAsSlice(gpa, size[0] * size[1] * 4) catch return failed;
    video.converter.convert(frame.picture, track.colors, track.orientation, size[0], size[1], out) catch return failed;
    return .{ .picture = .{ .ms = @as(u64, @intCast(@max(0, frame.ticks))) * ns_per_tick / ns_per_ms, .width = @intCast(size[0]), .height = @intCast(size[1]), .bgra = out } };
}

/// For tests on Linux: the brightness of a picture is its number, and they come in the order of the file.
const Fake = struct {
    given: usize = 0,

    fn load() ?Fake {
        return if (builtin.is_test) .{} else null;
    }

    fn open(_: *Fake, _: *const Mp4.Track) error{Unsupported}!void {}

    fn give(fake: *Fake, to: *Pictures, _: Text, ticks: i64) bool {
        fake.given += 1;
        const number: u8 = @intCast(@divFloor(ticks, 40 * ns_per_ms / ns_per_tick));
        const luma: [64 * 48]u8 = @splat(16 + number);
        const chroma: [32 * 24]u8 = @splat(128);
        return to.add(ticks, 64, 48, .{ &luma, &chroma, &chroma }, .{ 64, 32, 32 });
    }

    fn drain(_: *Fake, _: *Pictures) void {}
    fn flush(_: *Fake) void {}
};

const testing = std.testing;
const expectEqual = testing.expectEqual;

fn testNumber(video: *Mp4Video, want: Want) !?u64 {
    while (true) switch (video.next(want)) {
        .more => {},
        .end => return null,
        .picture => |picture| {
            const factor = 255.0 / 219.0;
            const number = @round(@as(f64, @floatFromInt(picture.bgra[0])) / factor);
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(picture.ms / 40)), number, 1);
            return picture.ms / 40;
        },
    };
}

test "pictures come in order, and after a jump from its time on" {
    if (Decoder != Fake) return;
    const all: Want = .{ .clock_ms = 0, .width = 64, .height = 48 };
    for ([_]struct { bytes: Text, first: usize, uneven: bool }{
        .{ .bytes = @embedFile("testdata/count.mp4"), .first = 0, .uneven = false },
        .{ .bytes = @embedFile("testdata/fragments.mp4"), .first = 3, .uneven = true },
    }) |file| {
        const video = try load().?.open(file.bytes);
        defer video.close();
        try expectEqual((75 + file.first) * 40, video.length());
        for (0..75) |number| {
            if (file.uneven and number % 5 == 2) continue;
            try expectEqual(file.first + number, try testNumber(video, all));
        }
        try expectEqual(null, try testNumber(video, all));
        for ([_]usize{ 40, 1, 74, 0, 31 }) |number| {
            video.seek((file.first + number) * 40 + 39);
            try expectEqual(file.first + number, try testNumber(video, all));
        }
        video.seek(1 << 40);
        try expectEqual(file.first + 74, try testNumber(video, all));
        try expectEqual(null, try testNumber(video, all));
    }
}

test "far behind the clock, it goes on with a key frame that is not over" {
    if (Decoder != Fake) return;
    const video = try load().?.open(@embedFile("testdata/count.mp4"));
    defer video.close();
    try expectEqual(0, try testNumber(video, .{ .clock_ms = 0, .width = 64, .height = 48 }));
    while (try testNumber(video, .{ .clock_ms = 2300, .width = 64, .height = 48 })) |number| if (number >= 55) break;
    try testing.expect(video.decoder.given < 60);
}

test "a file that promises an earlier picture until its end fills no memory" {
    if (Decoder != Fake) return;
    const video = try load().?.open(@embedFile("testdata/count.mp4"));
    defer video.close();
    // As if the last packet had the first picture.
    for (video.track.samples.items) |*sample| sample.rest = -1;
    var shown: usize = 0;
    while (try testNumber(video, .{ .clock_ms = 0, .width = 64, .height = 48 })) |_| {
        shown += 1;
        try testing.expect(video.decoded.list.items.len <= max_waiting);
    }
    try expectEqual(75, shown);
}

test "a jump to the end of a file that claims to last forever finds its last picture" {
    if (Decoder != Fake) return;
    const video = try load().?.open(@embedFile("testdata/count.mp4"));
    defer video.close();
    video.track.samples.items[74].pts = 1 << 60;
    video.track.stop = std.math.maxInt(i64);
    video.seek(std.math.maxInt(u64));
    try testing.expect(video.at > 0);
}
