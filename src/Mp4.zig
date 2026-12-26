//! Finds the packets of MP4 and MOV files. Only for macOS and Windows: their decoders get single packets
//! in the sandbox, as the readers that come with the systems want files, services or the registry. The
//! file is hostile, so nothing here trusts a size, an offset or a count.
const std = @import("std");
const yuv = @import("yuv.zig");
const Mp4 = @This();
const Text = []const u8;

/// Of all tracks. Ten hours of sound and video have fewer.
const max_samples = 1 << 22;
const max_tracks = 32;

pub const Codec = enum { h264, h265, aac };

pub const Sample = struct {
    /// In the units of the track, before the edit.
    pts: i64,
    /// The smallest `pts` of this packet and all that follow it in the file.
    rest: i64 = 0,
    offset: u32,
    size: u32,
    duration: u32,
    key: bool,
};

pub const Track = struct {
    codec: Codec,
    /// What the decoder has to know: the content of `avcC` or `hvcC`, or the AudioSpecificConfig.
    config: Text = "",
    id: u32 = 0,
    timescale: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Of a pixel, to its height.
    aspect: f64 = 1,
    colors: yuv.Colors = .{},
    orientation: yuv.Orientation = .{},
    channels: u32 = 0,
    rate: u32 = 0,
    /// The part of the track that is to show, in its units, and what comes before it.
    start: i64 = 0,
    stop: i64 = std.math.maxInt(i64),
    delay_ns: i64 = 0,
    samples: std.ArrayList(Sample) = .empty,

    /// Null for what the file hides.
    pub fn nsOf(self: *const Track, pts: i64) ?u64 {
        return if (pts < self.start or pts >= self.stop) null else @intCast(std.math.clamp(self.signedNs(pts), 0, std.math.maxInt(i64)));
    }

    /// Below 0 for what comes before the beginning.
    pub fn signedNs(self: *const Track, pts: i64) i64 {
        const ns = @divFloor((@as(i128, pts) - self.start) * std.time.ns_per_s, self.timescale) + self.delay_ns;
        return @intCast(std.math.clamp(ns, std.math.minInt(i64), std.math.maxInt(i64)));
    }

    pub fn length(self: *const Track) u64 {
        var end: i64 = self.start;
        for (self.samples.items) |sample| end = @max(end, sample.pts + sample.duration);
        return @intCast(std.math.clamp(self.signedNs(@min(end, self.stop)), 0, std.math.maxInt(i64)));
    }

    /// The last key packet up to a time, or the first packet.
    pub fn keyBefore(self: *const Track, ns: i64) usize {
        var found: usize = 0;
        for (self.samples.items, 0..) |sample, i| if (sample.key and self.signedNs(sample.pts) <= ns) {
            found = i;
        };
        return found;
    }
};

bytes: Text,
/// The first of each kind that is known.
video: ?Track = null,
sound: ?Track = null,

/// `bytes` have to stay. All else is in the arena.
pub fn open(arena: std.mem.Allocator, bytes: Text) error{ OutOfMemory, Unsupported }!Mp4 {
    if (bytes.len > std.math.maxInt(u32)) return error.Unsupported;
    var self: Mp4 = .{ .bytes = bytes };
    var defaults: Defaults = .{};
    var file: Boxes = .{ .bytes = bytes };
    while (file.next()) |box| if (box.is("moov")) {
        try self.readMovie(arena, box.body, &defaults);
        break;
    };
    file = .{ .bytes = bytes };
    while (file.next()) |box| if (box.is("moof")) try self.readFragment(arena, box, &defaults);
    for ([_]*?Track{ &self.video, &self.sound }) |place| if (place.*) |*track| {
        const samples = track.samples.items;
        if (samples.len == 0) {
            place.* = null;
            continue;
        }
        var rest: i64 = std.math.maxInt(i64);
        var i = samples.len;
        while (i > 0) {
            i -= 1;
            rest = @min(rest, samples[i].pts);
            samples[i].rest = rest;
        }
    };
    return self;
}

pub fn packet(self: *const Mp4, sample: Sample) Text {
    return self.bytes[sample.offset..][0..sample.size];
}

const Box = struct {
    name: *const [4]u8,
    body: Text,

    fn is(self: Box, name: *const [4]u8) bool {
        return std.mem.eql(u8, self.name, name);
    }
};

const Boxes = struct {
    bytes: Text,

    /// Null at the end, or where the boxes make no sense.
    fn next(self: *Boxes) ?Box {
        const short = int(u32, self.bytes, 0) orelse return null;
        if (self.bytes.len < 8) return null;
        const name = self.bytes[4..8];
        const head: usize = if (short == 1) 16 else 8;
        const size: u64 = switch (short) {
            0 => self.bytes.len,
            1 => int(u64, self.bytes, 8) orelse return null,
            else => short,
        };
        if (size < head or size > self.bytes.len) return null;
        defer self.bytes = self.bytes[@intCast(size)..];
        return .{ .name = name, .body = self.bytes[head..@intCast(size)] };
    }
};

/// The first box at the end of these names.
fn find(bytes: Text, path: []const *const [4]u8) ?Text {
    var at = bytes;
    for (path) |name| {
        var boxes: Boxes = .{ .bytes = at };
        at = while (boxes.next()) |box| {
            if (box.is(name)) break box.body;
        } else return null;
    }
    return at;
}

fn int(T: type, bytes: Text, at: usize) ?T {
    const size = @sizeOf(T);
    if (at > bytes.len or bytes.len - at < size) return null;
    return std.mem.readInt(T, bytes[at..][0..size], .big);
}

/// What `trex` says about the fragments of a track.
const Defaults = struct {
    tracks: [max_tracks]struct { id: u32, duration: u32, size: u32, flags: u32 } = undefined,
    count: usize = 0,
};

fn readMovie(self: *Mp4, arena: std.mem.Allocator, movie: Text, defaults: *Defaults) !void {
    const header = find(movie, &.{"mvhd"}) orelse return;
    const movie_scale = int(u32, header, if (header.len > 0 and header[0] == 1) 20 else 12) orelse return;
    if (find(movie, &.{"mvex"})) |extends| {
        var boxes: Boxes = .{ .bytes = extends };
        while (boxes.next()) |box| if (box.is("trex") and box.body.len >= 24 and defaults.count < max_tracks) {
            defaults.tracks[defaults.count] = .{ .id = int(u32, box.body, 4).?, .duration = int(u32, box.body, 12).?, .size = int(u32, box.body, 16).?, .flags = int(u32, box.body, 20).? };
            defaults.count += 1;
        };
    }
    var boxes: Boxes = .{ .bytes = movie };
    while (boxes.next()) |box| if (box.is("trak")) {
        var track = readTrack(box.body, movie_scale) orelse continue;
        const place = if (track.codec == .aac) &self.sound else &self.video;
        if (place.* != null) continue;
        try self.readSamples(arena, &track, find(box.body, &.{ "mdia", "minf", "stbl" }).?);
        place.* = track;
    };
}

/// Null for what no decoder here takes.
fn readTrack(bytes: Text, movie_scale: u32) ?Track {
    const header = find(bytes, &.{"tkhd"}) orelse return null;
    const media = find(bytes, &.{ "mdia", "mdhd" }) orelse return null;
    const descriptions = find(bytes, &.{ "mdia", "minf", "stbl", "stsd" }) orelse return null;
    if (header.len == 0 or media.len == 0 or descriptions.len < 8) return null;
    var entries: Boxes = .{ .bytes = descriptions[8..] };
    const entry = entries.next() orelse return null;
    const handler = int(u32, find(bytes, &.{ "mdia", "hdlr" }) orelse return null, 8) orelse return null;
    var track = switch (handler) {
        std.mem.readInt(u32, "vide", .big) => readVideo(entry),
        std.mem.readInt(u32, "soun", .big) => readSound(entry),
        else => null,
    } orelse return null;
    const is_long = header[0] == 1;
    track.id = int(u32, header, if (is_long) 20 else 12) orelse return null;
    track.timescale = int(u32, media, if (media[0] == 1) 20 else 12) orelse return null;
    if (track.timescale == 0) return null;
    track.orientation = orientationOf(header, if (is_long) 52 else 40);
    if (find(bytes, &.{ "edts", "elst" })) |edits| if (movie_scale > 0) readEdits(&track, edits, movie_scale);
    return track;
}

/// Takes the silence or pause at the beginning and the first part that shows, which is what cameras and
/// encoders write. A file with more parts shows all that follows.
fn readEdits(track: *Track, edits: Text, movie_scale: u32) void {
    const is_long = edits.len > 0 and edits[0] == 1;
    const size: usize = if (is_long) 20 else 12;
    const count = int(u32, edits, 4) orelse return;
    var at: usize = 8;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const duration: u64 = if (is_long) int(u64, edits, at) orelse return else int(u32, edits, at) orelse return;
        const time: i64 = if (is_long) int(i64, edits, at + 8) orelse return else int(i32, edits, at + 4) orelse return;
        at += size;
        if (time < 0) {
            const day = 86400 * std.time.ns_per_s;
            track.delay_ns = @min(day, track.delay_ns + @as(i64, @intCast(@min(day, @as(u128, duration) * std.time.ns_per_s / movie_scale))));
            continue;
        }
        track.start = @min(time, 1 << 60);
        if (index + 1 == count and duration > 0) {
            track.stop = track.start + @as(i64, @intCast(@min(1 << 60, (@as(u128, duration) * track.timescale + movie_scale / 2) / movie_scale)));
        }
        return;
    }
}

/// Clockwise, as the matrix turns the picture.
fn orientationOf(header: Text, at: usize) yuv.Orientation {
    var parts: [4]i32 = undefined;
    for (&parts, [_]usize{ 0, 4, 12, 16 }) |*part, offset| part.* = std.math.sign(int(i32, header, at + offset) orelse return .{});
    const known = [_][4]i32{ .{ 1, 0, 0, 1 }, .{ 0, 1, -1, 0 }, .{ -1, 0, 0, -1 }, .{ 0, -1, 1, 0 } };
    for (known, 0..) |matrix, quarters| {
        if (std.mem.eql(i32, &matrix, &parts)) return .{ .quarters = @intCast(quarters) };
        // Mirrored left to right first.
        if (std.mem.eql(i32, &.{ -matrix[0], -matrix[1], matrix[2], matrix[3] }, &parts)) return .{ .quarters = @intCast(quarters), .mirrored = true };
    }
    return .{};
}

fn readVideo(entry: Box) ?Track {
    const codec: Codec = if (entry.is("avc1") or entry.is("avc3")) .h264 else if (entry.is("hvc1") or entry.is("hev1")) .h265 else return null;
    const fixed = 78;
    if (entry.body.len < fixed) return null;
    const inside = entry.body[fixed..];
    var track: Track = .{ .codec = codec, .width = int(u16, entry.body, 24).?, .height = int(u16, entry.body, 26).? };
    track.config = find(inside, &.{if (codec == .h264) "avcC" else "hvcC"}) orelse return null;
    var said: Description = .{};
    if (codec == .h264) {
        const sps = parameters(track.config) orelse return null;
        said = readSps(sps) orelse return null;
        track.width = said.width;
        track.height = said.height;
    } else {
        // 8 bits and four pixels to a pair of chroma samples.
        if (track.config.len < 23 or track.config[16] & 3 != 1 or track.config[17] & 7 != 0 or track.config[18] & 7 != 0) return null;
    }
    if (find(inside, &.{"pasp"})) |box| {
        said.aspect = .{ int(u32, box, 0) orelse 1, int(u32, box, 4) orelse 1 };
    }
    if (find(inside, &.{"colr"})) |box| if (box.len >= 10 and std.mem.eql(u8, box[0..4], "nclx") or box.len >= 10 and std.mem.eql(u8, box[0..4], "nclc")) {
        if (said.primaries == Description.unknown) said.primaries = int(u16, box, 4).?;
        if (said.transfer == Description.unknown) said.transfer = int(u16, box, 6).?;
        if (said.matrix == Description.unknown) said.matrix = int(u16, box, 8).?;
        if (box.len > 10 and codec == .h265) said.full_range = box[10] & 0x80 != 0;
    };
    const aspect = @as(f64, @floatFromInt(said.aspect[0])) / @as(f64, @floatFromInt(@max(1, said.aspect[1])));
    // Nothing real is beyond.
    if (aspect > 0.1 and aspect < 10) track.aspect = aspect;
    track.colors = said.colors(track.height) orelse return null;
    return track;
}

/// The first sequence parameter set in `avcC`.
fn parameters(config: Text) ?Text {
    if (config.len < 8 or config[5] & 31 == 0) return null;
    const size = int(u16, config, 6).?;
    if (config.len - 8 < size) return null;
    return config[8..][0..size];
}

/// The units of `avcC` or `hvcC` that a decoder needs before the first picture.
pub const Parameters = struct {
    config: Text,
    at: usize,
    /// Of the units left of this kind, and the kinds after it.
    units: usize = 0,
    kinds: usize,
    hevc: bool,

    /// `config` is one that `open` took.
    pub fn of(track: *const Track) Parameters {
        const hevc = track.codec == .h265;
        return if (hevc)
            .{ .config = track.config, .at = 23, .kinds = if (track.config.len > 22) track.config[22] else 0, .hevc = true }
        else
            .{ .config = track.config, .at = 5, .kinds = 2, .hevc = false };
    }

    pub fn next(self: *Parameters) ?Text {
        while (self.units == 0) {
            if (self.kinds == 0) return null;
            if (self.hevc) {
                self.units = int(u16, self.config, self.at + 1) orelse return null;
                self.at += 3;
            } else {
                if (self.at >= self.config.len) return null;
                const mask: u8 = if (self.kinds == 2) 31 else 255;
                self.units = self.config[self.at] & mask;
                self.at += 1;
            }
            self.kinds -= 1;
        }
        self.units -= 1;
        const size = int(u16, self.config, self.at) orelse return null;
        self.at += 2;
        if (self.config.len - self.at < size) return null;
        defer self.at += size;
        return self.config[self.at..][0..size];
    }
};

/// How many bytes hold the length of a unit in a packet.
pub fn unitHeader(track: *const Track) usize {
    const at: usize = if (track.codec == .h265) 21 else 4;
    return if (at < track.config.len) @as(usize, track.config[at] & 3) + 1 else 4;
}

/// The numbers are those of ITU-T H.273.
const Description = struct {
    const unknown = 2;

    width: u32 = 0,
    height: u32 = 0,
    aspect: [2]u32 = .{ 1, 1 },
    full_range: bool = false,
    primaries: u16 = unknown,
    transfer: u16 = unknown,
    matrix: u16 = unknown,

    /// Null for HDR, wide colours and what is no YCbCr.
    fn colors(self: Description, height: u32) ?yuv.Colors {
        const bt2020 = 9;
        const pq = 16;
        const hlg = 18;
        if (self.primaries == bt2020 or self.transfer == pq or self.transfer == hlg) return null;
        return .{
            .full_range = self.full_range,
            .matrix = switch (self.matrix) {
                1 => .bt709,
                // FCC differs from BT.601 by a hundredth.
                4, 5, 6 => .bt601,
                // As most players do for files that do not say.
                unknown => if (height > 576) .bt709 else .bt601,
                else => return null,
            },
        };
    }
};

/// The bits of a parameter set, without the bytes that keep a start code out of it.
const Bits = struct {
    bytes: Text,
    at: usize = 0,

    fn bit(self: *Bits) !u1 {
        const byte = self.at / 8;
        if (byte >= self.bytes.len) return error.End;
        if (self.at % 8 == 0 and byte >= 2 and self.bytes[byte] == 3 and self.bytes[byte - 1] == 0 and self.bytes[byte - 2] == 0) {
            self.at += 8;
            return self.bit();
        }
        defer self.at += 1;
        return @truncate(self.bytes[byte] >> @intCast(7 - self.at % 8));
    }

    fn take(self: *Bits, count: usize) !u32 {
        var value: u32 = 0;
        for (0..count) |_| value = value << 1 | try self.bit();
        return value;
    }

    /// Exp-Golomb.
    fn number(self: *Bits) !u32 {
        var zeros: usize = 0;
        while (try self.bit() == 0) zeros += 1;
        if (zeros > 31) return error.End;
        return (@as(u32, 1) << @intCast(zeros)) - 1 + try self.take(zeros);
    }

    fn signed(self: *Bits) !i32 {
        const value = try self.number();
        const half: i32 = @intCast(value / 2);
        return if (value % 2 == 1) half + 1 else -half;
    }
};

/// Null for anything but 8 bits with four pixels to a pair of chroma samples.
fn readSps(sps: Text) ?Description {
    if (sps.len < 4) return null;
    return readSpsBits(sps[1], .{ .bytes = sps, .at = 32 }) catch null;
}

fn readSpsBits(profile: u8, from: Bits) !?Description {
    var bits = from;
    var said: Description = .{};
    _ = try bits.number();
    if (std.mem.findScalar(u8, &.{ 100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135 }, profile) != null) {
        if (try bits.number() != 1 or try bits.number() != 0 or try bits.number() != 0) return null;
        _ = try bits.bit();
        if (try bits.bit() == 1) for (0..8) |index| if (try bits.bit() == 1) {
            var last: i32 = 8;
            var next: i32 = 8;
            for (0..if (index < 6) 16 else 64) |_| {
                if (next != 0) next = @mod(last +% try bits.signed(), 256);
                if (next != 0) last = next;
            }
        };
    }
    _ = try bits.number();
    switch (try bits.number()) {
        0 => _ = try bits.number(),
        1 => {
            _ = try bits.bit();
            _ = try bits.number();
            _ = try bits.number();
            const cycle = try bits.number();
            if (cycle > 255) return null;
            for (0..cycle) |_| _ = try bits.number();
        },
        else => {},
    }
    _ = try bits.number();
    _ = try bits.bit();
    const blocks_wide = try bits.number();
    const blocks_high = try bits.number();
    const max_blocks = yuv.max_side / 16;
    if (blocks_wide >= max_blocks or blocks_high >= max_blocks) return null;
    const progressive = try bits.bit();
    if (progressive == 0) _ = try bits.bit();
    _ = try bits.bit();
    var crop: [4]u32 = @splat(0);
    if (try bits.bit() == 1) for (&crop) |*side| {
        side.* = try bits.number();
        if (side.* > yuv.max_side) return null;
    };
    const fields: u32 = 2 - @as(u32, progressive);
    const width = (blocks_wide + 1) * 16;
    const height = (blocks_high + 1) * 16 * fields;
    const cut_wide = (crop[0] + crop[1]) * 2;
    const cut_high = (crop[2] + crop[3]) * 2 * fields;
    if (cut_wide >= width or cut_high >= height) return null;
    said.width = width - cut_wide;
    said.height = height - cut_high;
    if (try bits.bit() == 0) return said;
    if (try bits.bit() == 1) {
        const shapes = [_][2]u32{ .{ 1, 1 }, .{ 1, 1 }, .{ 12, 11 }, .{ 10, 11 }, .{ 16, 11 }, .{ 40, 33 }, .{ 24, 11 }, .{ 20, 11 }, .{ 32, 11 }, .{ 80, 33 }, .{ 18, 11 }, .{ 15, 11 }, .{ 64, 33 }, .{ 160, 99 }, .{ 4, 3 }, .{ 3, 2 }, .{ 2, 1 } };
        const shape = try bits.take(8);
        if (shape < shapes.len) said.aspect = shapes[shape];
        if (shape == 255) said.aspect = .{ try bits.take(16), try bits.take(16) };
    }
    if (try bits.bit() == 1) _ = try bits.bit();
    if (try bits.bit() == 1) {
        _ = try bits.take(3);
        said.full_range = try bits.bit() == 1;
        if (try bits.bit() == 1) {
            said.primaries = @intCast(try bits.take(8));
            said.transfer = @intCast(try bits.take(8));
            said.matrix = @intCast(try bits.take(8));
        }
    }
    return said;
}

fn readSound(entry: Box) ?Track {
    if (!entry.is("mp4a") or entry.body.len < 28) return null;
    // QuickTime has longer entries, and puts the box in another one.
    const fixed: usize = switch (int(u16, entry.body, 8).?) {
        1 => 28 + 16,
        2 => 28 + 36,
        else => 28,
    };
    if (entry.body.len < fixed) return null;
    const inside = entry.body[fixed..];
    const stream = find(inside, &.{"esds"}) orelse find(inside, &.{ "wave", "esds" }) orelse return null;
    if (stream.len < 4) return null;
    var track: Track = .{ .codec = .aac, .config = specificConfig(stream[4..]) orelse return null };
    var bits: Bits = .{ .bytes = track.config };
    // An `at` of its own, as this has no bytes to leave out.
    readSpecific(&track, &bits) catch return null;
    return if (track.rate == 0 or track.channels == 0) null else track;
}

/// Of an MPEG-4 elementary stream descriptor, if it holds AAC.
fn specificConfig(bytes: Text) ?Text {
    var at = bytes;
    const es = descriptor(&at, 3) orelse return null;
    if (es.len < 3) return null;
    const flags = es[2];
    var skip: usize = 3;
    if (flags & 0x80 != 0) skip += 2;
    if (flags & 0x40 != 0) skip += 1 + @as(usize, if (es.len > skip) es[skip] else return null);
    if (flags & 0x20 != 0) skip += 2;
    if (skip > es.len) return null;
    at = es[skip..];
    const config = descriptor(&at, 4) orelse return null;
    const aac = 0x40;
    if (config.len < 13 or config[0] != aac) return null;
    at = config[13..];
    const specific = descriptor(&at, 5) orelse return null;
    return if (specific.len < 2 or specific.len > 64) null else specific;
}

fn descriptor(bytes: *Text, tag: u8) ?Text {
    if (bytes.len < 2 or bytes.*[0] != tag) return null;
    var size: usize = 0;
    var at: usize = 1;
    while (at < 5) {
        if (at >= bytes.len) return null;
        const byte = bytes.*[at];
        at += 1;
        size = size << 7 | byte & 127;
        if (byte & 128 == 0) break;
    }
    if (bytes.len - at < size) return null;
    return bytes.*[at..][0..size];
}

fn readSpecific(track: *Track, bits: *Bits) !void {
    const known = [_]u32{ 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 };
    const kind = try bits.take(5);
    // Low complexity, or with the two additions for low bit rates.
    if (kind != 2 and kind != 5 and kind != 29) return;
    const index = try bits.take(4);
    track.rate = if (index == 15) try bits.take(24) else if (index < known.len) known[index] else 0;
    const channels = try bits.take(4);
    track.channels = if (channels <= 6) channels else if (channels == 7) 8 else 0;
    if (track.rate < 7350 or track.rate > 96000) track.rate = 0;
}

fn add(self: *const Mp4, arena: std.mem.Allocator, track: *Track, offset: u64, sample: Sample) error{OutOfMemory}!bool {
    if (track.samples.items.len >= max_samples) return false;
    const end = std.math.add(u64, offset, sample.size) catch return false;
    // A file that was cut plays up to there.
    if (end > self.bytes.len) return false;
    if (sample.size == 0) return true;
    var known = sample;
    known.offset = @intCast(offset);
    try track.samples.append(arena, known);
    return true;
}

/// A table of runs: how many samples, and a value for them.
const Runs = struct {
    table: Text,
    at: usize = 8,
    left: u32 = 0,
    value: u32 = 0,

    fn next(self: *Runs) ?u32 {
        while (self.left == 0) {
            self.left = int(u32, self.table, self.at) orelse return null;
            self.value = int(u32, self.table, self.at + 4) orelse return null;
            self.at += 8;
        }
        self.left -= 1;
        return self.value;
    }
};

/// Far from any overflow, whatever follows.
fn bounded(time: i64) i64 {
    return std.math.clamp(time, -(1 << 60), 1 << 60);
}

fn readSamples(self: *const Mp4, arena: std.mem.Allocator, track: *Track, table: Text) !void {
    const sizes = find(table, &.{"stsz"}) orelse return;
    const same_size = int(u32, sizes, 4) orelse return;
    const count = int(u32, sizes, 8) orelse return;
    const chunks = find(table, &.{"stsc"}) orelse return;
    const wide = find(table, &.{"co64"});
    const offsets = wide orelse find(table, &.{"stco"}) orelse return;
    const keys = find(table, &.{"stss"});
    var durations: Runs = .{ .table = find(table, &.{"stts"}) orelse return };
    var shifts: ?Runs = if (find(table, &.{"ctts"})) |shift| .{ .table = shift } else null;
    var time: i64 = 0;
    var index: u32 = 0;
    var key_at: usize = 8;
    var chunk: u32 = 1;
    var run: usize = 8;
    while (index < count) : (chunk += 1) {
        while (int(u32, chunks, run + 12)) |first| {
            if (first > chunk) break;
            run += 12;
        }
        const per_chunk = int(u32, chunks, run + 4) orelse return;
        // Another description would need another decoder.
        if (int(u32, chunks, run + 8) != 1) return;
        const place = 8 + @as(usize, chunk - 1) * @as(usize, if (wide != null) 8 else 4);
        var offset: u64 = if (wide != null) int(u64, offsets, place) orelse return else int(u32, offsets, place) orelse return;
        for (0..per_chunk) |_| {
            if (index >= count) return;
            const size = if (same_size > 0) same_size else int(u32, sizes, 12 + @as(usize, index) * 4) orelse return;
            const duration = durations.next() orelse return;
            const shift: i32 = if (shifts) |*runs| @bitCast(runs.next() orelse 0) else 0;
            index += 1;
            const key = if (keys) |list| is_key: {
                while (int(u32, list, key_at)) |number| {
                    if (number >= index) break :is_key number == index;
                    key_at += 4;
                }
                break :is_key false;
            } else true;
            if (!try self.add(arena, track, offset, .{ .pts = bounded(time + shift), .offset = 0, .size = size, .duration = duration, .key = key })) return;
            offset += size;
            time = bounded(time + duration);
        }
    }
}

fn readFragment(self: *Mp4, arena: std.mem.Allocator, fragment: Box, defaults: *const Defaults) !void {
    // Offsets count from the first byte of the box.
    const begin = @intFromPtr(fragment.name.ptr) - 4 - @intFromPtr(self.bytes.ptr);
    var boxes: Boxes = .{ .bytes = fragment.body };
    while (boxes.next()) |box| if (box.is("traf")) {
        const header = find(box.body, &.{"tfhd"}) orelse continue;
        const flags = int(u32, header, 0) orelse continue;
        const id = int(u32, header, 4) orelse continue;
        const track = for ([_]*?Track{ &self.video, &self.sound }) |place| {
            if (place.*) |*track| if (track.id == id) break track;
        } else continue;
        var usual = for (defaults.tracks[0..defaults.count]) |known| {
            if (known.id == id) break known;
        } else continue;
        var base: u64 = begin;
        var at: usize = 8;
        if (flags & 1 != 0) {
            base = int(u64, header, at) orelse continue;
            at += 8;
        }
        if (flags & 2 != 0) at += 4;
        for ([_]struct { u32, *u32 }{ .{ 8, &usual.duration }, .{ 16, &usual.size }, .{ 32, &usual.flags } }) |field| if (flags & field[0] != 0) {
            field[1].* = int(u32, header, at) orelse break;
            at += 4;
        };
        const last = track.samples.getLastOrNull();
        var time: i64 = if (last) |sample| bounded(sample.pts + sample.duration) else 0;
        if (find(box.body, &.{"tfdt"})) |decode| if (decode.len > 0) {
            time = bounded(if (decode[0] == 1) @bitCast(int(u64, decode, 4) orelse continue) else int(u32, decode, 4) orelse continue);
        };
        var offset = base;
        var runs: Boxes = .{ .bytes = box.body };
        while (runs.next()) |run| if (run.is("trun")) {
            if (!try self.readRun(arena, track, run.body, usual.duration, usual.size, usual.flags, base, &offset, &time)) return;
        };
    };
}

/// False if nothing more of the file is of use.
fn readRun(self: *const Mp4, arena: std.mem.Allocator, track: *Track, run: Text, duration: u32, size: u32, flags: u32, base: u64, offset: *u64, time: *i64) !bool {
    const has = int(u32, run, 0) orelse return true;
    const count = int(u32, run, 4) orelse return true;
    // Without bytes of their own nothing limits how many there are.
    if (size == 0 and has & 0x200 == 0) return true;
    var at: usize = 8;
    if (has & 1 != 0) {
        const shift = int(i32, run, at) orelse return true;
        offset.* = std.math.cast(u64, @as(i128, base) + shift) orelse return false;
        at += 4;
    }
    var first_flags: ?u32 = null;
    if (has & 4 != 0) {
        first_flags = int(u32, run, at) orelse return true;
        at += 4;
    }
    for (0..count) |index| {
        var own: [4]u32 = .{ duration, size, if (index == 0) first_flags orelse flags else flags, 0 };
        for (&own, [_]u32{ 0x100, 0x200, 0x400, 0x800 }) |*value, bit| if (has & bit != 0) {
            value.* = int(u32, run, at) orelse return true;
            at += 4;
        };
        const not_key = 1 << 16;
        const shift: i32 = @bitCast(own[3]);
        if (!try self.add(arena, track, offset.*, .{ .pts = bounded(time.* + shift), .offset = 0, .size = own[1], .duration = own[0], .key = own[2] & not_key == 0 })) return false;
        offset.* += own[1];
        time.* = bounded(time.* + own[0]);
    }
    return true;
}

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

fn testOpen(arena: *std.heap.ArenaAllocator, bytes: Text) !Mp4 {
    arena.* = .init(testing.allocator);
    errdefer arena.deinit();
    return open(arena.allocator(), bytes);
}

test "the pictures of a file are found with their times, and those of fragments too" {
    for ([_]struct { bytes: Text, count: usize, begin: u64 = 0, uneven: bool = false }{
        .{ .bytes = @embedFile("testdata/count.mp4"), .count = 75 },
        .{ .bytes = @embedFile("testdata/fragments.mp4"), .count = 75, .begin = 120, .uneven = true },
        .{ .bytes = @embedFile("testdata/hevc.mp4"), .count = 10 },
    }, 0..) |file, index| {
        errdefer std.debug.print("file {d}\n", .{index});
        var arena: std.heap.ArenaAllocator = undefined;
        const clip = try testOpen(&arena, file.bytes);
        defer arena.deinit();
        const track = clip.video.?;
        try expect(track.samples.items[0].key);
        var seen: [75]bool = @splat(false);
        for (track.samples.items) |sample| {
            const ms = track.nsOf(sample.pts).? / std.time.ns_per_ms;
            const number = (ms - file.begin) / 40;
            try expectEqual(file.begin + number * 40, ms);
            try expect(!seen[number]);
            seen[number] = true;
            // The first bytes are the length of the first unit in the packet.
            try expect(int(u32, clip.packet(sample), 0).? < sample.size);
        }
        for (seen[0..file.count], 0..) |was, number| try expectEqual(!file.uneven or number % 5 != 2, was);
        try expectEqual((file.begin + file.count * 40) * std.time.ns_per_ms, track.length());
        const key = track.samples.items[track.keyBefore(std.math.maxInt(i64))];
        try expect(key.key and track.keyBefore(0) == 0);
    }
}

test "the parameter sets are found, also in a damaged description" {
    var random: std.Random.DefaultPrng = .init(6);
    const r = random.random();
    for ([_]Text{ @embedFile("testdata/count.mp4"), @embedFile("testdata/hevc.mp4") }) |bytes| {
        var arena: std.heap.ArenaAllocator = undefined;
        var track = (try testOpen(&arena, bytes)).video.?;
        defer arena.deinit();
        try expectEqual(4, unitHeader(&track));
        const known: Text = if (track.codec == .h264) &.{ 7, 8 } else &.{ 32, 33, 34 };
        var sets: Parameters = .of(&track);
        for (known) |kind| {
            const first = sets.next().?[0];
            try expectEqual(kind, if (track.codec == .h264) first & 31 else first >> 1);
        }
        for (0..1000) |_| {
            const config = try testing.allocator.dupe(u8, track.config);
            defer testing.allocator.free(config);
            config[r.uintLessThan(usize, config.len)] = r.int(u8);
            var damaged = track;
            damaged.config = config[0..r.uintAtMost(usize, config.len)];
            _ = unitHeader(&damaged);
            sets = .of(&damaged);
            while (sets.next()) |_| {}
        }
    }
}

test "sound is found with what its decoder has to know" {
    for ([_]struct { bytes: Text, rate: u32, channels: u32, ms: f64 }{
        .{ .bytes = @embedFile("testdata/tone.m4a"), .rate = 44100, .channels = 1, .ms = 1000 },
        .{ .bytes = @embedFile("testdata/fragments.m4a"), .rate = 48000, .channels = 1, .ms = 4000 },
        .{ .bytes = @embedFile("testdata/count.mp4"), .rate = 48000, .channels = 1, .ms = 2000 },
    }) |file| {
        var arena: std.heap.ArenaAllocator = undefined;
        const clip = try testOpen(&arena, file.bytes);
        defer arena.deinit();
        const track = clip.sound.?;
        try expectEqual(file.rate, track.rate);
        try expectEqual(file.channels, track.channels);
        try testing.expectApproxEqAbs(file.ms, @as(f64, @floatFromInt(track.length())) / std.time.ns_per_ms, 45);
    }
}

test "colours, pixels and turns are read, and what would look wrong is refused" {
    var arena: std.heap.ArenaAllocator = undefined;
    {
        const track = (try testOpen(&arena, @embedFile("testdata/count.mp4"))).video.?;
        defer arena.deinit();
        try expectEqual(yuv.Colors{ .matrix = .bt601 }, track.colors);
        try expectEqual([2]u32{ 128, 96 }, [2]u32{ track.width, track.height });
        try expectEqual(1, track.aspect);
    }
    {
        const track = (try testOpen(&arena, @embedFile("testdata/wide709.mp4"))).video.?;
        defer arena.deinit();
        try expectEqual(yuv.Colors{ .matrix = .bt709 }, track.colors);
        try expectEqual(2, track.aspect);
    }
    {
        const track = (try testOpen(&arena, @embedFile("testdata/full601.mp4"))).video.?;
        defer arena.deinit();
        try expectEqual(yuv.Colors{ .matrix = .bt601, .full_range = true }, track.colors);
    }
    for ([_]Text{ @embedFile("testdata/ten.mp4"), @embedFile("testdata/pq.mp4"), "clip", "" }) |bytes| {
        defer arena.deinit();
        try expectEqual(null, (try testOpen(&arena, bytes)).video);
    }
    for (0..4) |quarters| {
        var file = @embedFile("testdata/count.mp4").*;
        const matrix = std.mem.find(u8, &file, "tkhd").? + 4 + 40;
        const turns = [_][4]i32{ .{ 1, 0, 0, 1 }, .{ 0, 1, -1, 0 }, .{ -1, 0, 0, -1 }, .{ 0, -1, 1, 0 } };
        for (turns[quarters], [_]usize{ 0, 4, 12, 16 }) |part, offset| std.mem.writeInt(i32, file[matrix + offset ..][0..4], part << 16, .big);
        const track = (try testOpen(&arena, &file)).video.?;
        defer arena.deinit();
        try expectEqual(yuv.Orientation{ .quarters = @intCast(quarters) }, track.orientation);
    }
}

test "a damaged or cut file only has packets that are in it" {
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    const files = [_]Text{ @embedFile("testdata/count.mp4"), @embedFile("testdata/fragments.mp4"), @embedFile("testdata/hevc.mp4"), @embedFile("testdata/tone.m4a"), @embedFile("testdata/fragments.m4a") };
    for (0..@import("build_options").fuzz_rounds * 10) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const file = try testing.allocator.dupe(u8, files[round % files.len]);
        defer testing.allocator.free(file);
        for (0..r.intRangeAtMost(usize, 1, 8)) |_| {
            // Most of it is in the first and last few thousand bytes.
            const near = r.uintLessThan(usize, @min(4000, file.len));
            const at = if (r.boolean()) near else file.len - 1 - near;
            file[at] = switch (r.uintLessThan(u8, 3)) {
                0 => r.int(u8),
                1 => 0xff,
                else => file[at] ^ @as(u8, 1) << r.int(u3),
            };
        }
        const bytes = file[0..if (r.uintLessThan(u8, 4) > 0) file.len else r.uintAtMost(usize, file.len)];
        var arena: std.heap.ArenaAllocator = undefined;
        const clip = try testOpen(&arena, bytes);
        defer arena.deinit();
        for ([_]?Track{ clip.video, clip.sound }) |maybe| if (maybe) |track| {
            _ = track.length();
            _ = track.keyBefore(r.int(i64));
            for (track.samples.items) |sample| {
                _ = track.nsOf(sample.pts);
                try expectEqual(sample.size, clip.packet(sample).len);
            }
        };
    }
}

test "a run of empty packets costs no time, however many it claims" {
    const mp4: Mp4 = .{ .bytes = "" };
    var track: Track = .{ .codec = .aac };
    var offset: u64 = 0;
    var time: i64 = 0;
    const run = [_]u8{ 0, 0, 0, 0, 255, 255, 255, 255 };
    try expect(try mp4.readRun(testing.allocator, &track, &run, 1, 0, 0, 0, &offset, &time));
    try expectEqual(0, time);
}
