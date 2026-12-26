//! The process that decodes a voice message or another sound file, and all it says to the app.
//!
//! The app sends the length of the clip and the clip, then one `Request` at a time. The helper answers
//! the clip and each request with one `Reply`. Neither side trusts the other.
const std = @import("std");
const builtin = @import("builtin");
const OggOpus = @import("OggOpus.zig");
const sandbox = @import("sandbox.zig");
const SystemClip = @import("SystemClip.zig");
const SystemSound = if (builtin.os.tag == .linux) @import("SystemSound.zig") else @import("Mp4Sound.zig");
const VideoHelper = @import("VideoHelper.zig");
const max_bytes = @import("MediaPlayer.zig").max_bytes;
const Text = []const u8;

/// What the helper decodes with. Each has its own sandbox.
pub const Kind = enum {
    own,
    /// The libraries of the system, for MP4 and WebM files.
    system,
    /// The same, for the pictures of a video.
    video,

    /// The argument that makes the program this helper.
    pub fn flag(self: Kind) Text {
        return switch (self) {
            .own => "--decode-sound",
            .system => "--decode-system-sound",
            .video => "--decode-system-video",
        };
    }

    pub fn ofFlag(argument: Text) ?Kind {
        return for (std.enums.values(Kind)) |kind| {
            if (std.mem.eql(u8, argument, kind.flag())) break kind;
        } else null;
    }

    /// For the sound of a clip.
    pub fn ofClip(bytes: Text) Kind {
        return if (SystemClip.Container.of(bytes) != null) .system else .own;
    }
};
/// Left and right, at 48 kHz.
pub const Frame = [2]f32;
pub const rate = 48000;
/// The most frames in a reply.
pub const max_chunk = 4096;

pub const Request = struct {
    kind: enum(u8) { read = 1, seek = 2 },
    /// The frame to go to.
    value: u64 = 0,

    pub fn write(self: Request, to: sandbox.Handle) !void {
        return writeMessage(to, @backingInt(self.kind), self.value);
    }
};

pub const Reply = struct {
    kind: enum(u8) {
        /// The clip can be read. The value is its length in frames, or 0 if unknown.
        opened = 1,
        /// It is no sound that this can decode.
        unsupported,
        /// That many frames follow, at least one.
        sound,
        /// Nothing is left.
        end,
        sought,
    },
    value: u64 = 0,

    pub fn read(from: sandbox.Handle) error{ Closed, Invalid }!Reply {
        return readMessage(Reply, from);
    }
};

pub fn writeMessage(to: sandbox.Handle, kind: u8, value: u64) !void {
    var message: [9]u8 = undefined;
    message[0] = kind;
    std.mem.writeInt(u64, message[1..], value, .little);
    try sandbox.writeAll(to, &message);
}

pub fn readMessage(Message: type, from: sandbox.Handle) error{ Closed, Invalid }!Message {
    var message: [9]u8 = undefined;
    try sandbox.readAll(from, &message);
    return .{
        .kind = std.enums.fromInt(@FieldType(Message, "kind"), message[0]) orelse return error.Invalid,
        .value = std.mem.readInt(u64, message[1..], .little),
    };
}

/// All of the helper. It ends when the app closes its side.
pub fn run(kind: Kind) noreturn {
    (if (kind == .video) VideoHelper.serve() else serve(kind)) catch {};
    // The usual exit runs code of libraries, which the sandbox kills.
    if (builtin.os.tag == .windows) std.process.exit(0) else std.c._exit(0);
}

fn serve(kind: Kind) !void {
    // Files of the system can only be opened before.
    const system = if (kind == .system) SystemSound.load() else null;
    try sandbox.enter(if (kind == .system and builtin.os.tag == .linux) .system_decoder else .strict);
    const gpa = std.heap.c_allocator;
    const in = sandbox.stdin();
    const out = sandbox.stdout();
    const bytes = try readClip(gpa);
    defer std.crypto.secureZero(u8, bytes);

    const decoder = (if (kind == .system) Decoder.openWith(system, bytes) else Decoder.open(gpa, bytes)) catch return writeReply(out, .{ .kind = .unsupported });
    defer decoder.close(gpa);
    try writeReply(out, .{ .kind = .opened, .value = decoder.length() });
    var chunk: [max_chunk]Frame = undefined;
    defer std.crypto.secureZero(Frame, &chunk);
    while (true) {
        const request = try readMessage(Request, in);
        switch (request.kind) {
            .read => {
                const count = decoder.read(&chunk);
                try writeReply(out, if (count > 0) .{ .kind = .sound, .value = count } else .{ .kind = .end });
                try sandbox.writeAll(out, std.mem.sliceAsBytes(chunk[0..count]));
            },
            .seek => {
                try decoder.seek(request.value);
                try writeReply(out, .{ .kind = .sought });
            },
        }
    }
}

/// Of the app. The first thing that a helper gets.
pub fn writeClip(to: sandbox.Handle, bytes: Text) !void {
    var size: [8]u8 = undefined;
    std.mem.writeInt(u64, &size, bytes.len, .little);
    try sandbox.writeAll(to, &size);
    try sandbox.writeAll(to, bytes);
}

/// It stays as long as the helper.
pub fn readClip(gpa: std.mem.Allocator) ![]u8 {
    var size: [8]u8 = undefined;
    try sandbox.readAll(sandbox.stdin(), &size);
    const len = std.mem.readInt(u64, &size, .little);
    if (len > max_bytes) return error.TooLarge;
    const bytes = try gpa.alloc(u8, @intCast(len));
    errdefer std.crypto.secureZero(u8, bytes);
    try sandbox.readAll(sandbox.stdin(), bytes);
    return bytes;
}

fn writeReply(to: sandbox.Handle, reply: Reply) !void {
    return writeMessage(to, @backingInt(reply.kind), reply.value);
}

const Format = enum(c_int) { wav, flac, mp3 };

const FileDecoder = opaque {};
extern fn zatrix_decoder_open(bytes: [*]const u8, len: usize, format: Format) ?*FileDecoder;
extern fn zatrix_decoder_length(self: *FileDecoder) u64;
extern fn zatrix_decoder_read(self: *FileDecoder, out: [*]Frame, frames: u32) u32;
extern fn zatrix_decoder_seek(self: *FileDecoder, frame: u64) c_int;
extern fn zatrix_decoder_close(self: *FileDecoder) void;

pub const Decoder = union(enum) {
    opus: *Opus,
    file: *FileDecoder,
    system: *SystemSound,

    fn openWith(system: ?*SystemSound, bytes: Text) !Decoder {
        return .{ .system = try (system orelse return error.Unsupported).open(bytes) };
    }

    /// `bytes` have to stay until `close`. What the file calls itself does not matter.
    pub fn open(gpa: std.mem.Allocator, bytes: Text) !Decoder {
        if (std.mem.startsWith(u8, bytes, "OggS")) return .{ .opus = try .open(gpa, bytes) };
        const format = detect(bytes) orelse return error.Unsupported;
        return .{ .file = zatrix_decoder_open(bytes.ptr, bytes.len, format) orelse return error.Unsupported };
    }

    pub fn close(self: Decoder, gpa: std.mem.Allocator) void {
        switch (self) {
            .opus => |opus| opus.close(gpa),
            .file => |file| zatrix_decoder_close(file),
            .system => |system| system.close(),
        }
    }

    pub fn length(self: Decoder) u64 {
        return switch (self) {
            .opus => |opus| opus.ogg.length(),
            .file => |file| zatrix_decoder_length(file),
            .system => |system| system.length(),
        };
    }

    /// Returns 0 at the end.
    pub fn read(self: Decoder, out: []Frame) usize {
        return switch (self) {
            .opus => |opus| opus.read(out),
            .file => |file| zatrix_decoder_read(file, out.ptr, @intCast(out.len)),
            .system => |system| system.read(out),
        };
    }

    pub fn seek(self: Decoder, frame: u64) error{Failed}!void {
        switch (self) {
            .opus => |opus| opus.seek(frame),
            .system => |system| system.seek(frame),
            .file => |file| {
                const end = zatrix_decoder_length(file);
                // The MP3 decoder cannot go to the end.
                if (zatrix_decoder_seek(file, if (end > 0) @min(frame, end - 1) else frame) == 0) return error.Failed;
            },
        }
    }
};

/// The MP3 decoder looks for sound in anything, so only what begins like one gets there.
fn detect(bytes: Text) ?Format {
    if (bytes.len < 12) return null;
    if (std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE")) return .wav;
    if (std.mem.eql(u8, bytes[0..4], "fLaC")) return .flac;
    if (std.mem.eql(u8, bytes[0..3], "ID3")) return .mp3;
    const header = std.mem.readInt(u32, bytes[0..4], .big);
    const sync = header >> 21 == 0x7ff;
    const version = header >> 19 & 3;
    const layer = header >> 17 & 3;
    const bit_rate = header >> 12 & 15;
    const sample_rate = header >> 10 & 3;
    return if (sync and version != 1 and layer != 0 and bit_rate != 15 and sample_rate != 3) .mp3 else null;
}

const OpusDecoder = opaque {};
extern fn opus_decoder_get_size(channels: c_int) c_int;
extern fn opus_decoder_init(self: *OpusDecoder, sample_rate: i32, channels: c_int) c_int;
extern fn opus_decoder_ctl(self: *OpusDecoder, request: c_int, ...) c_int;
extern fn opus_decode_float(self: *OpusDecoder, data: [*]const u8, len: i32, out: [*]Frame, frames: c_int, fec: c_int) c_int;

const Opus = struct {
    ogg: OggOpus,
    arena: std.heap.ArenaAllocator,
    state: []align(16) u8,
    /// Decoded or missing frames that are not to hear.
    skip: u64,
    /// What is to hear of this stream after them.
    left: u64,
    /// `skip` and `left` are already those of the stream that begins.
    ready: bool = true,
    /// Comes before `frames`.
    silence: u64 = 0,
    frames: [5760]Frame = undefined,
    at: usize = 0,
    count: usize = 0,
    /// The beginning of the next stream, while this one is not over.
    pending: ?OggOpus.Packet = null,

    fn open(gpa: std.mem.Allocator, bytes: Text) !*Opus {
        const self = try gpa.create(Opus);
        errdefer gpa.destroy(self);
        self.* = .{ .ogg = undefined, .arena = .init(gpa), .state = undefined, .skip = 0, .left = 0 };
        errdefer self.arena.deinit();
        self.ogg = try .init(self.arena.allocator(), bytes);
        self.state = try gpa.alignedAlloc(u8, .@"16", @intCast(opus_decoder_get_size(2)));
        self.seek(0);
        return self;
    }

    fn close(self: *Opus, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.state);
        gpa.free(self.state);
        self.arena.deinit();
        std.crypto.secureZero(u8, std.mem.asBytes(self));
        gpa.destroy(self);
    }

    fn seek(self: *Opus, frame: u64) void {
        const to = self.ogg.seek(@min(frame, self.ogg.length()));
        self.skip = to.skip;
        self.left = to.left;
        self.ready = true;
        self.silence = 0;
        self.at = 0;
        self.count = 0;
        self.pending = null;
    }

    fn read(self: *Opus, out: []Frame) usize {
        var done: usize = 0;
        while (done < out.len) {
            const decoded = self.count - self.at;
            const available = if (self.silence > 0) self.silence else decoded;
            if (available == 0 or self.left == 0) {
                if (!self.decode()) break;
                continue;
            }
            const drop = self.skip > 0;
            const wanted: u64 = if (drop) self.skip else @min(self.left, out.len - done);
            const n: u64 = @min(available, wanted);
            if (!drop) {
                const to = out[done..][0..@intCast(n)];
                if (self.silence > 0) @memset(to, .{ 0, 0 }) else @memcpy(to, self.frames[self.at..][0..to.len]);
                done += to.len;
                self.left -= n;
            } else self.skip -= n;
            if (self.silence > 0) self.silence -= n else self.at += @intCast(n);
        }
        return done;
    }

    /// Goes on to the next packet. False at the end.
    fn decode(self: *Opus) bool {
        self.silence = 0;
        self.at = 0;
        self.count = 0;
        const packet = self.pending orelse self.ogg.next();
        self.pending = null;
        if (packet == null or packet.?.first and !self.ready) if (self.left > 0) {
            // The stream has less than it said.
            self.pending = packet;
            self.skip = 0;
            self.silence = self.left;
            return true;
        };
        const now = packet orelse return false;
        const decoder: *OpusDecoder = @ptrCast(self.state.ptr);
        if (now.first) {
            if (!self.ready) {
                self.skip = now.head.pre_skip;
                self.left = self.ogg.linkLength();
            }
            self.ready = false;
            const set_gain = 4034;
            if (opus_decoder_init(decoder, rate, 2) != 0) return false;
            _ = opus_decoder_ctl(decoder, set_gain, @as(c_int, now.head.gain_q8));
        }
        if (self.left == 0) return true;
        self.silence = now.gap;
        const samples = OggOpus.samples(now.data);
        if (samples == 0) return true;
        const got = if (now.too_long) -1 else opus_decode_float(decoder, now.data.ptr, @intCast(now.data.len), &self.frames, self.frames.len, 0);
        if (got > 0) self.count = @intCast(got) else self.silence += samples;
        return true;
    }
};

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

fn expectNear(expected: u64, actual: u64, slack: u64) !void {
    if (@max(expected, actual) - @min(expected, actual) <= slack) return;
    std.debug.print("expected about {d}, got {d}\n", .{ expected, actual });
    return error.TestUnexpectedResult;
}

/// All sound from where the decoder is.
fn readRest(decoder: Decoder) ![]Frame {
    var all: std.ArrayList(Frame) = .empty;
    errdefer all.deinit(testing.allocator);
    while (true) {
        const n = decoder.read(try all.addManyAsSlice(testing.allocator, 1000));
        all.items.len -= 1000 - n;
        if (n == 0) return all.toOwnedSlice(testing.allocator);
    }
}

fn decodeAll(bytes: Text) ![]Frame {
    const decoder: Decoder = try .open(testing.allocator, bytes);
    defer decoder.close(testing.allocator);
    return readRest(decoder);
}

/// How often the left side goes up through 0, which is the frequency for a second of a tone.
pub fn waves(frames: []const Frame) usize {
    var count: usize = 0;
    for (frames[0 .. frames.len - 1], frames[1..]) |a, b| {
        if (a[0] < 0 and b[0] >= 0) count += 1;
    }
    return count;
}

fn loudness(frames: []const Frame, side: usize) f32 {
    var sum: f32 = 0;
    for (frames) |frame| sum += frame[side] * frame[side];
    return @sqrt(sum / @as(f32, @floatFromInt(frames.len)));
}

/// A tone of 500 Hz without a file, 16 bits, mono.
pub fn testWav(comptime frames: usize) [44 + frames * 2]u8 {
    var out: [44 + frames * 2]u8 = undefined;
    @memcpy(out[0..44], "RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\xbb\x00\x00\x00\x77\x01\x00\x02\x00\x10\x00data\x00\x00\x00\x00");
    std.mem.writeInt(u32, out[4..8], 36 + frames * 2, .little);
    std.mem.writeInt(u32, out[40..44], frames * 2, .little);
    for (0..frames) |i| {
        const angle = @as(f32, @floatFromInt(i % 96)) / 96 * std.math.tau;
        std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], @intFromFloat(@sin(angle) * 8000), .little);
    }
    return out;
}

test "every format gives its tone at the right speed and length" {
    const wav = testWav(rate);
    const Case = struct { bytes: Text, frames: usize, slack: usize, waves: usize, noise: usize = 1 };
    for ([_]Case{
        .{ .bytes = &wav, .frames = rate, .slack = 0, .waves = 500 },
        .{ .bytes = @embedFile("testdata/mono.ogg"), .frames = rate, .slack = 0, .waves = 500 },
        .{ .bytes = @embedFile("testdata/stereo.ogg"), .frames = rate / 2, .slack = 0, .waves = 250 },
        .{ .bytes = @embedFile("testdata/tone.flac"), .frames = rate / 4, .slack = 16, .waves = 125 },
        .{ .bytes = @embedFile("testdata/tone.mp3"), .frames = rate, .slack = 1200, .waves = 500, .noise = 15 },
    }) |case| {
        const decoder: Decoder = try .open(testing.allocator, case.bytes);
        defer decoder.close(testing.allocator);
        const frames = try readRest(decoder);
        defer testing.allocator.free(frames);
        try expectNear(case.frames, frames.len, case.slack);
        try expectNear(frames.len, decoder.length(), 16);
        try expectNear(case.waves, waves(frames), case.noise);
        try expect(loudness(frames, 0) > 0.02);
    }
}

test "stereo keeps its sides" {
    const frames = try decodeAll(@embedFile("testdata/stereo.ogg"));
    defer testing.allocator.free(frames);
    try testing.expectApproxEqRel(4, loudness(frames, 0) / loudness(frames, 1), 0.2);
}

test "after a jump comes the sound of that time" {
    const wav = testWav(rate);
    for ([_]Text{ &wav, @embedFile("testdata/mono.ogg"), @embedFile("testdata/stereo.ogg"), @embedFile("testdata/tone.flac"), @embedFile("testdata/tone.mp3") }, 0..) |bytes, index| {
        errdefer std.debug.print("file {d}\n", .{index});
        const all = try decodeAll(bytes);
        defer testing.allocator.free(all);
        const decoder: Decoder = try .open(testing.allocator, bytes);
        defer decoder.close(testing.allocator);
        // Backwards too, and to both ends.
        for ([_]usize{ all.len / 2, all.len / 5, 0, all.len - 1000, all.len }) |target| {
            try decoder.seek(target);
            const rest = try readRest(decoder);
            defer testing.allocator.free(rest);
            errdefer std.debug.print("to {d}\n", .{target});
            try expectNear(all.len - target, rest.len, 16);
            var difference: f32 = 0;
            for (0..@min(rest.len, all.len - target)) |i| difference = @max(difference, @abs(rest[i][0] - all[target + i][0]));
            // A resampler may be a fraction of a frame of the file off. Half a wave would be 0.23.
            try expect(difference < 0.1);
        }
    }
}

test "a chained file plays all its streams" {
    const file = @embedFile("testdata/mono.ogg") ++ @embedFile("testdata/stereo.ogg");
    const frames = try decodeAll(file);
    defer testing.allocator.free(frames);
    try expectEqual(rate + rate / 2, frames.len);
    const second = try decodeAll(@embedFile("testdata/stereo.ogg"));
    defer testing.allocator.free(second);
    try testing.expectEqualSlices(Frame, second, frames[rate..]);
}

test "a lost page is silence of its length" {
    const file = @embedFile("testdata/mono.ogg");
    const whole = try decodeAll(file);
    defer testing.allocator.free(whole);
    // The sixth page, in the middle of the sound.
    var from: usize = 0;
    for (0..5) |_| from = std.mem.findPos(u8, file, from + 4, "OggS").?;
    const to = std.mem.findPos(u8, file, from + 4, "OggS").?;
    const holed = try std.mem.concat(testing.allocator, u8, &.{ file[0..from], file[to..] });
    defer testing.allocator.free(holed);
    const frames = try decodeAll(holed);
    defer testing.allocator.free(frames);
    try expectEqual(whole.len, frames.len);
    var silent: usize = 0;
    for (frames) |frame| silent += @intFromBool(frame[0] == 0 and frame[1] == 0);
    try expect(silent >= rate / 20 and silent < rate / 5);
    try testing.expectApproxEqRel(loudness(whole[rate - 4800 ..], 0), loudness(frames[rate - 4800 ..], 0), 0.1);
}

test "the gain of the file counts" {
    var file = @embedFile("testdata/mono.ogg").*;
    const plain = try decodeAll(&file);
    defer testing.allocator.free(plain);
    const head = std.mem.find(u8, &file, "OpusHead").?;
    // Minus 6 dB.
    std.mem.writeInt(i16, file[head + 16 ..][0..2], -1541, .little);
    OggOpus.repair(&file);
    const quiet = try decodeAll(&file);
    defer testing.allocator.free(quiet);
    try testing.expectApproxEqRel(0.5, loudness(quiet, 0) / loudness(plain, 0), 0.01);
}

test "what is no sound is refused" {
    for ([_]Text{ "", "OggS", "RIFF", "RIFF\x00\x00\x00\x00WAVEfmt ", "fLaC\x00\x00\x00\x00\x00\x00\x00\x00", "\x89PNG\r\n\x1a\n\x00\x00\x00\x00", "<!DOCTYPE html>", "\xff\xf1\x50\x80\x00\x1f\xfc\x00\x00\x00\x00\x00\x00", "ID3\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00" }) |bytes| {
        try testing.expectError(error.Unsupported, Decoder.open(testing.allocator, bytes));
    }
}

test "damaged Opus files keep to the rules" {
    var random: std.Random.DefaultPrng = .init(testing.random_seed);
    const r = random.random();
    errdefer std.debug.print("seed {d}\n", .{testing.random_seed});
    var out: [max_chunk]Frame = undefined;
    for (0..@import("build_options").fuzz_rounds) |_| {
        const source: Text = if (r.boolean()) @embedFile("testdata/mono.ogg") else @embedFile("testdata/stereo.ogg");
        const file = try std.mem.concat(testing.allocator, u8, &.{ source, source });
        defer testing.allocator.free(file);
        for (0..r.uintLessThan(usize, 12)) |_| {
            const at = r.uintLessThan(usize, file.len);
            switch (r.uintLessThan(u8, 3)) {
                0 => file[at] = r.int(u8),
                1 => file[at] ^= @as(u8, 1) << r.int(u3),
                else => r.bytes(file[at..][0..@min(file.len - at, r.uintLessThan(usize, 40))]),
            }
        }
        const bytes = file[0..if (r.boolean()) file.len else r.uintLessThan(usize, file.len)];
        // Or nothing damaged would get past the reader.
        OggOpus.repair(bytes);
        const decoder = Decoder.open(testing.allocator, bytes) catch continue;
        defer decoder.close(testing.allocator);
        const length = decoder.length();
        const target = r.uintAtMost(u64, length);
        if (r.boolean()) try decoder.seek(target);
        // A page can claim hours of silence.
        var total: u64 = 0;
        for (0..200) |_| {
            const n = decoder.read(&out);
            total += n;
            if (n == 0) break;
        }
        try expect(total <= length);
        try decoder.seek(target);
        try decoder.seek(length);
        try expectEqual(0, decoder.read(&out));
    }
}
