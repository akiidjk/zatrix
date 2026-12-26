//! The sound of an MP4 file, with a decoder of macOS or Windows that takes one packet at a time. In the
//! helper of `SoundHelper.zig` only, with the same contract as `SystemSound.zig` for Linux.
const std = @import("std");
const builtin = @import("builtin");
const helper = @import("SoundHelper.zig");
const Mp4 = @import("Mp4.zig");
const Mp4Sound = @This();
const Text = []const u8;
const Frame = helper.Frame;
const gpa = std.heap.c_allocator;

const Decoder = switch (builtin.os.tag) {
    .macos => @import("VideoToolbox.zig").Sound,
    .windows => @import("MediaFoundation.zig").Sound,
    else => Fake,
};

const max_failed = @import("Mp4Video.zig").max_failed;
/// AAC needs the packets before the one it decodes.
const lead_ns = 100 * std.time.ns_per_ms;

const Converter = opaque {};
extern fn zatrix_converter_open(channels: u32, rate: u32) ?*Converter;
extern fn zatrix_converter_run(self: *Converter, in: [*]const f32, in_frames: *u64, out: [*]Frame, out_frames: *u64) c_int;
extern fn zatrix_converter_close(self: *Converter) void;

/// What the decoder gives: samples of all channels in turn.
pub const Samples = struct {
    list: std.ArrayList(f32) = .empty,
    channels: u32 = 0,
    rate: u32 = 0,

    /// False if it is more than any packet holds.
    pub fn add(self: *Samples, more: []const f32) bool {
        if (self.list.items.len + more.len > 1 << 20) return false;
        self.list.appendSlice(gpa, more) catch return false;
        return true;
    }

    fn clear(self: *Samples) void {
        std.crypto.secureZero(f32, self.list.items);
        self.list.clearRetainingCapacity();
    }

    pub fn deinit(self: *Samples) void {
        self.clear();
        self.list.deinit(gpa);
    }
};

var instance: Mp4Sound = undefined;

decoder: Decoder,
arena: std.heap.ArenaAllocator = .init(gpa),
clip: Mp4 = undefined,
track: *Mp4.Track = undefined,
at: usize = 0,
samples: Samples = .{},
/// Packets in a row that the decoder did not take.
failed: usize = 0,
converter: ?*Converter = null,
pending: std.ArrayList(Frame) = .empty,
taken: usize = 0,
/// The time of the next frame out of the converter, in frames.
position: i64 = 0,
/// Sound before this frame is not to hear.
skip: i64 = 0,

/// Null if the system has no decoder. For the start of the helper.
pub fn load() ?*Mp4Sound {
    instance = .{ .decoder = Decoder.load() orelse return null };
    return &instance;
}

/// `bytes` have to stay as long as the helper.
pub fn open(sound: *Mp4Sound, bytes: Text) error{Unsupported}!*Mp4Sound {
    sound.clip = Mp4.open(sound.arena.allocator(), bytes) catch return error.Unsupported;
    sound.track = if (sound.clip.sound) |*track| track else return error.Unsupported;
    try sound.decoder.open(sound.track);
    sound.seek(0);
    while (sound.pending.items.len == 0) if (!sound.advance()) return error.Unsupported;
    return sound;
}

pub fn close(sound: *Mp4Sound) void {
    sound.forget();
    sound.samples.deinit();
    sound.pending.deinit(gpa);
    if (sound.converter) |converter| zatrix_converter_close(converter);
    sound.arena.deinit();
}

pub fn length(sound: *const Mp4Sound) u64 {
    return @intCast(framesOf(@intCast(sound.track.length())));
}

/// Returns 0 at the end.
pub fn read(sound: *Mp4Sound, out: []Frame) usize {
    while (sound.taken == sound.pending.items.len) {
        sound.forget();
        if (!sound.advance()) return 0;
    }
    const rest = sound.pending.items[sound.taken..];
    const n = @min(rest.len, out.len);
    @memcpy(out[0..n], rest[0..n]);
    sound.taken += n;
    return n;
}

pub fn seek(sound: *Mp4Sound, frame: u64) void {
    const to: i64 = @intCast(@min(frame, sound.length()));
    sound.forget();
    sound.samples.clear();
    sound.decoder.flush();
    if (sound.converter) |converter| zatrix_converter_close(converter);
    sound.converter = null;
    sound.skip = to;
    const list = sound.track.samples.items;
    const early = @divFloor(@as(i128, to) * std.time.ns_per_s, helper.rate) - lead_ns;
    sound.at = for (list, 0..) |sample, i| {
        if (sound.track.signedNs(sample.pts) > early) break i -| 1;
    } else list.len;
    if (sound.at < list.len) sound.position = framesOf(sound.track.signedNs(list[sound.at].pts));
}

fn forget(sound: *Mp4Sound) void {
    std.crypto.secureZero(Frame, sound.pending.items);
    sound.pending.clearRetainingCapacity();
    sound.taken = 0;
}

/// Decodes a packet. False at the end.
fn advance(sound: *Mp4Sound) bool {
    if (sound.at >= sound.track.samples.items.len) return false;
    const sample = sound.track.samples.items[sound.at];
    sound.at += 1;
    if (sound.decoder.give(&sound.samples, sound.clip.packet(sample))) {
        sound.failed = 0;
        return sound.convert();
    }
    sound.failed += 1;
    // None yet, or too many.
    if (sound.samples.rate == 0 or sound.failed == max_failed) return false;
    // What follows stays in time.
    sound.samples.clear();
    const silence: [1024 * 6]f32 = @splat(0);
    return sound.samples.add(silence[0 .. 1024 * sound.samples.channels]) and sound.convert();
}

fn convert(sound: *Mp4Sound) bool {
    const samples = &sound.samples;
    defer samples.clear();
    if (samples.list.items.len == 0) return true;
    if (samples.channels == 0 or samples.channels > 6) return false;
    const converter = sound.converter orelse zatrix_converter_open(samples.channels, samples.rate) orelse return false;
    sound.converter = converter;
    const stop = framesOf(@intCast(sound.track.length()));
    var in = samples.list.items;
    while (true) {
        var out: [2048]Frame = undefined;
        defer std.crypto.secureZero(Frame, &out);
        var took: u64 = in.len / samples.channels;
        var made: u64 = out.len;
        if (zatrix_converter_run(converter, in.ptr, &took, &out, &made) == 0) return false;
        in = in[@intCast(took * samples.channels)..];
        if (took == 0 and made == 0) return true;
        const count: i64 = @intCast(made);
        const from = std.math.clamp(sound.skip - sound.position, 0, count);
        const to = std.math.clamp(stop - sound.position, from, count);
        sound.pending.appendSlice(gpa, out[@intCast(from)..@intCast(to)]) catch return false;
        sound.position += count;
    }
}

fn framesOf(ns: i64) i64 {
    return @intCast(@divFloor(@as(i128, ns) * helper.rate + std.time.ns_per_s / 2, std.time.ns_per_s));
}

/// For tests on Linux: a tone that knows where in the file it is.
const Fake = struct {
    first: Text = "",
    rate: u32 = 0,

    fn load() ?Fake {
        return if (builtin.is_test) .{} else null;
    }

    fn open(fake: *Fake, track: *const Mp4.Track) error{Unsupported}!void {
        fake.rate = track.rate;
    }

    fn give(fake: *Fake, to: *Samples, packet: Text) bool {
        to.channels = 1;
        to.rate = fake.rate;
        const number = for (instance.track.samples.items, 0..) |sample, i| {
            if (instance.clip.packet(sample).ptr == packet.ptr) break i;
        } else return false;
        var tone: [1024]f32 = undefined;
        for (&tone, 0..) |*value, i| value.* = 0.5 * @sin(@as(f32, @floatFromInt(@mod(number * 1024 + i, fake.rate))) * 500 * std.math.tau / @as(f32, @floatFromInt(fake.rate)));
        return to.add(&tone);
    }

    fn flush(_: *Fake) void {}
};

test "sound has the speed and length of its file, and after a jump comes the sound of that time" {
    if (Decoder != Fake) return;
    const gpa_ = std.testing.allocator;
    for ([_]Text{ @embedFile("testdata/tone.m4a"), @embedFile("testdata/fragments.m4a") }) |file| {
        const sound = try load().?.open(file);
        defer sound.close();
        const all = try gpa_.alloc(Frame, 300_000);
        defer gpa_.free(all);
        const rest = try gpa_.alloc(Frame, 300_000);
        defer gpa_.free(rest);
        const total = readAll(sound, all);
        try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(sound.length())), @as(f64, @floatFromInt(total)), 64);
        try std.testing.expectApproxEqAbs(400, @as(f64, @floatFromInt(helper.waves(all[4800..][0..38400]))), 1);
        for ([_]usize{ total / 2, 0, 777, total - 3000 }) |target| {
            sound.seek(target);
            const count = readAll(sound, rest);
            try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(total - target)), @as(f64, @floatFromInt(count)), 64);
            var difference: f32 = 0;
            for (rest[0 .. count - 64], all[target..][0 .. count - 64]) |a, b| difference = @max(difference, @abs(a[0] - b[0]));
            try std.testing.expect(difference < 0.05);
        }
        sound.seek(std.math.maxInt(u64));
        try std.testing.expectEqual(0, sound.read(rest));
    }
}

fn readAll(sound: *Mp4Sound, out: []Frame) usize {
    var at: usize = 0;
    while (true) {
        const n = sound.read(out[at..]);
        if (n == 0) return at;
        at += n;
    }
}
