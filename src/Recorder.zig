//! Records one voice message from the microphone that the user chose, as mono Opus in memory.
//!
//! A sound server can keep any call waiting, so the recorder has a thread that opens the microphone,
//! encodes and closes it again. Nobody waits for that thread, and it may outlive the app's `Io`, so it
//! uses nothing of it. The sound is wiped when it is no longer needed and never reaches the disk.
const std = @import("std");
const OggOpus = @import("OggOpus.zig");
const zeroing_gpa = @import("session.zig").zeroing_gpa;
const DeviceId = @import("calls/Devices.zig").Id;
const Recorder = @This();
const Io = std.Io;

const rate = 48_000;
const packet = OggOpus.written_packet;
/// Half an hour is some 5 MiB.
pub const max_minutes = 30;
const max_frames = max_minutes * 60 * rate;
/// Less is a click by mistake.
const min_frames = rate / 4;
/// 1.4 s. A power of two.
const ring_frames = 1 << 16;
const tick_ms = 10;
/// How long a microphone may give nothing.
const stall_ms = 3_000;

/// Heights from 0 to 1024, as MSC3246 has them.
pub const Waveform = [100]u16;

/// `zatrix_microphone_open` has the same order.
pub const Input = enum(c_int) {
    system,
    /// The null device, which gives silence in its time.
    silent,
    /// Only PulseAudio, or what speaks its protocol. For tests with a server of their own.
    pulse,
    /// No device but a tone, faster than its time. For tests.
    tone,
};

pub const Voice = struct {
    /// An Ogg file, of `zeroing_gpa`.
    bytes: []u8,
    duration_ms: u64,
    waveform: Waveform,
    /// It ended before the user stopped it.
    is_cut: bool,
};

pub const State = enum(u8) {
    /// The system may ask the user first.
    opening,
    recording,
    /// `voice` is there.
    done,
    no_microphone,
    /// Hardly any sound came before the end.
    too_short,
    /// Not even noise, as from a microphone that is muted or not allowed.
    silence,
    failed,
};

/// The user of the recorder and the thread. The last to leave frees it.
owners: std.atomic.Value(u8) = .init(2),
input: Input,
/// Ends with a zero. Without that device the default one records.
microphone: [DeviceId.max:0]u8 = @splat(0),
wanted: std.atomic.Value(enum(u8) { record, finish, drop }) = .init(.record),
state: std.atomic.Value(State) = .init(.opening),
/// How much was recorded, and how loud the last of it is, from 0 to 1.
frames: std.atomic.Value(u64) = .init(0),
level: std.atomic.Value(f32) = .init(0),
voice: ?Voice = null,

ring: [ring_frames]f32 = undefined,
pushed: std.atomic.Value(u64) = .init(0),
taken: std.atomic.Value(u64) = .init(0),
/// The device is in `take`.
is_taking: std.atomic.Value(bool) = .init(false),

// Of the thread.
encoder: ?[]align(16) u8 = null,
pre_skip: u16 = 0,
data: std.ArrayList(u8) = .empty,
lengths: std.ArrayList(u16) = .empty,
/// The loudest sample of each packet.
peaks: std.ArrayList(f32) = .empty,

/// How many may hang before no more start.
const max_threads = 3;
var threads: std.atomic.Value(u32) = .init(0);

/// Give it back with `leave`.
pub fn start(input: Input, microphone: []const u8) error{Failed}!*Recorder {
    const self = zeroing_gpa.create(Recorder) catch return error.Failed;
    errdefer zeroing_gpa.destroy(self);
    self.* = .{ .input = input };
    if (microphone.len <= DeviceId.max) @memcpy(self.microphone[0..microphone.len], microphone);
    errdefer _ = threads.fetchSub(1, .acq_rel);
    if (threads.fetchAdd(1, .acq_rel) >= max_threads) return error.Failed;
    const thread = std.Thread.spawn(.{}, run, .{self}) catch return error.Failed;
    thread.detach();
    return self;
}

/// `state` says when it is done, soon after.
pub fn finish(self: *Recorder) void {
    self.wanted.store(.finish, .release);
}

/// Gives up what `takeVoice` did not take. Returns at once.
pub fn leave(self: *Recorder) void {
    self.wanted.store(.drop, .release);
    self.release();
}

/// Once it is done.
pub fn takeVoice(self: *Recorder) Voice {
    defer self.voice = null;
    return self.voice.?;
}

pub fn elapsedMs(self: *const Recorder) u64 {
    return self.frames.load(.acquire) / (rate / 1000);
}

fn release(self: *Recorder) void {
    if (self.owners.fetchSub(1, .acq_rel) > 1) return;
    if (self.voice) |voice| zeroing_gpa.free(voice.bytes);
    self.wipe();
    zeroing_gpa.destroy(self);
}

/// What only the thread needs.
fn wipe(self: *Recorder) void {
    if (self.encoder) |state| zeroing_gpa.free(state);
    self.encoder = null;
    self.data.clearAndFree(zeroing_gpa);
    self.lengths.clearAndFree(zeroing_gpa);
    self.peaks.clearAndFree(zeroing_gpa);
}

const Device = opaque {};
extern fn zatrix_microphone_open(input: Input, id: [*:0]const u8, take: *const fn (*Recorder, [*]const f32, u32) callconv(.c) void, user: *Recorder) ?*Device;
extern fn zatrix_device_start(self: *Device) c_int;
extern fn zatrix_device_close(self: *Device) void;

const OpusEncoder = opaque {};
extern fn opus_encoder_get_size(channels: c_int) c_int;
extern fn opus_encoder_init(self: *OpusEncoder, sample_rate: i32, channels: c_int, application: c_int) c_int;
extern fn opus_encoder_ctl(self: *OpusEncoder, request: c_int, ...) c_int;
extern fn opus_encode_float(self: *OpusEncoder, in: [*]const f32, frames: c_int, out: [*]u8, max_bytes: i32) i32;

fn run(self: *Recorder) void {
    var device: ?*Device = null;
    const state = self.record(&device) catch .failed;
    // The voice is there before the device closes, which can take forever. Nothing else is left by then.
    // `take` either sees the order or is waited for, which is only as long as it copies.
    self.wanted.store(.drop, .seq_cst);
    while (self.is_taking.load(.seq_cst)) std.Thread.yield() catch {};
    std.crypto.secureZero(f32, &self.ring);
    self.state.store(state, .release);
    if (device) |open| zatrix_device_close(open);
    _ = threads.fetchSub(1, .acq_rel);
    self.release();
}

fn record(self: *Recorder, device: *?*Device) !State {
    // Only for its clock.
    const io = Io.Threaded.global_single_threaded.io();
    defer self.wipe();
    try self.openEncoder();
    if (self.input != .tone) {
        device.* = zatrix_microphone_open(self.input, &self.microphone, take, self) orelse return .no_microphone;
        // It can take so long that nobody wants it any more.
        if (self.wanted.load(.acquire) != .record) return .too_short;
        if (zatrix_device_start(device.*.?) == 0) return .no_microphone;
    }
    self.state.store(.recording, .release);
    var waited: u32 = 0;
    var frames: [packet]f32 = undefined;
    defer std.crypto.secureZero(f32, &frames);
    while (true) {
        const wanted = self.wanted.load(.acquire);
        if (wanted == .drop) return .failed;
        const before = self.taken.raw;
        while (self.pull(&frames)) try self.encode(&frames);
        const is_cut = self.frames.raw >= max_frames or waited >= stall_ms;
        if (wanted == .finish or is_cut) return self.close(&frames, is_cut);
        waited = if (self.taken.raw == before) waited + tick_ms else 0;
        if (self.input == .tone) self.playTone();
        io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
    }
}

fn openEncoder(self: *Recorder) !void {
    const voip = 2048;
    const set_bitrate = 4002;
    const get_lookahead = 4027;
    self.encoder = try zeroing_gpa.alignedAlloc(u8, .@"16", @intCast(opus_encoder_get_size(1)));
    const encoder: *OpusEncoder = @ptrCast(self.encoder.?.ptr);
    var lookahead: i32 = 0;
    // What MSC3245 suggests.
    if (opus_encoder_init(encoder, rate, 1, voip) != 0 or
        opus_encoder_ctl(encoder, set_bitrate, @as(c_int, 24_000)) != 0 or
        opus_encoder_ctl(encoder, get_lookahead, &lookahead) != 0) return error.Failed;
    self.pre_skip = @intCast(lookahead);
}

/// Runs on the thread of the device. Drops what does not fit.
fn take(self: *Recorder, in: [*]const f32, count: u32) callconv(.c) void {
    self.is_taking.store(true, .seq_cst);
    defer self.is_taking.store(false, .release);
    if (self.wanted.load(.seq_cst) != .record) return;
    const pushed = self.pushed.raw;
    const n = @min(count, ring_frames - (pushed - self.taken.load(.acquire)));
    for (in[0..@intCast(n)], pushed..) |sample, at| {
        self.ring[@intCast(at % ring_frames)] = if (std.math.isFinite(sample)) std.math.clamp(sample, -1, 1) else 0;
    }
    self.pushed.store(pushed + n, .release);
}

/// Fills a packet. False if there is less.
fn pull(self: *Recorder, out: *[packet]f32) bool {
    if (self.pushed.load(.acquire) - self.taken.raw < packet) return false;
    self.pullSome(out);
    return true;
}

fn pullSome(self: *Recorder, out: []f32) void {
    for (out, self.taken.raw..) |*sample, at| sample.* = self.ring[@intCast(at % ring_frames)];
    self.taken.store(self.taken.raw + out.len, .release);
    var peak: f32 = 0;
    for (out) |sample| peak = @max(peak, @abs(sample));
    self.level.store(peak, .release);
    _ = self.frames.fetchAdd(out.len, .acq_rel);
}

fn encode(self: *Recorder, in: *const [packet]f32) !void {
    // As long as Opus makes one of a frame.
    const room = try self.data.addManyAsSlice(zeroing_gpa, 1275);
    const len = opus_encode_float(@ptrCast(self.encoder.?.ptr), in, packet, room.ptr, @intCast(room.len));
    if (len <= 0) return error.Failed;
    self.data.items.len -= room.len - @as(usize, @intCast(len));
    try self.lengths.append(zeroing_gpa, @intCast(len));
    var peak: f32 = 0;
    for (in) |sample| peak = @max(peak, @abs(sample));
    try self.peaks.append(zeroing_gpa, peak);
}

fn close(self: *Recorder, frames: *[packet]f32, is_cut: bool) !State {
    const left: usize = @intCast(@min(packet, self.pushed.load(.acquire) - self.taken.raw));
    @memset(frames, 0);
    self.pullSome(frames[0..left]);
    const heard = self.frames.raw;
    if (heard == 0 and is_cut) return .no_microphone;
    if (heard < min_frames) return .too_short;
    if (left > 0) try self.encode(frames);
    const loudest = std.mem.max(f32, self.peaks.items);
    if (loudest == 0) return .silence;
    const waveform = heights(self.peaks.items, loudest);
    // The end is still in the encoder.
    @memset(frames, 0);
    while (self.lengths.items.len * packet < heard + self.pre_skip) try self.encode(frames);
    self.voice = .{
        .bytes = try OggOpus.write(zeroing_gpa, self.pre_skip, heard, self.lengths.items, self.data.items),
        .duration_ms = heard / (rate / 1000),
        .waveform = waveform,
        .is_cut = is_cut,
    };
    return .done;
}

/// The loudest is as high as it gets, as most people speak softly into a microphone.
fn heights(peaks: []const f32, loudest: f32) Waveform {
    var bars: Waveform = undefined;
    for (&bars, 0..) |*bar, i| {
        const from = i * peaks.len / bars.len;
        const to = @max(from + 1, (i + 1) * peaks.len / bars.len);
        bar.* = @round(std.mem.max(f32, peaks[from..to]) / loudest * 1024);
    }
    return bars;
}

/// 440 Hz, whose second half second is silent.
fn playTone(self: *Recorder) void {
    var out: [packet * 2]f32 = undefined;
    for (&out, self.pushed.raw..) |*sample, at| {
        const phase = @as(f32, @floatFromInt(at % rate)) * 440 * 2 * std.math.pi / rate;
        sample.* = if (at / (rate / 2) == 1) 0 else @sin(phase) / 4;
    }
    self.take(&out, out.len);
}

const testing = std.testing;
const expect = testing.expect;
const helper = @import("SoundHelper.zig");

/// Records until there are `ms`, and what comes then.
fn testRecord(input: Input, ms: u64) !struct { *Recorder, State } {
    const self = try start(input, "no such microphone");
    errdefer self.leave();
    for (0..4000) |_| {
        if (self.elapsedMs() >= ms) self.finish();
        switch (self.state.load(.acquire)) {
            .opening, .recording => try testing.io.sleep(.fromMilliseconds(2), .awake),
            else => |state| return .{ self, state },
        }
    }
    return error.Timeout;
}

test "what the microphone hears comes out of the decoder, as long and as loud" {
    const self, const state = try testRecord(.tone, 1500);
    defer self.leave();
    try testing.expectEqual(.done, state);
    const voice = self.takeVoice();
    defer zeroing_gpa.free(voice.bytes);
    try expect(voice.duration_ms >= 1500 and !voice.is_cut);
    // Some 24 kbit/s.
    try expect(voice.bytes.len < voice.duration_ms * 5);
    try testing.expectEqual(1024, voice.waveform[0]);
    // The silence from 0.5 to 1 s.
    try testing.expectEqual(0, voice.waveform[@intCast(75_000 / voice.duration_ms)]);

    const decoder: helper.Decoder = try .open(testing.allocator, voice.bytes);
    defer decoder.close(testing.allocator);
    try testing.expectEqual(voice.duration_ms, decoder.length() / 48);
    var all: std.ArrayList(helper.Frame) = .empty;
    defer all.deinit(testing.allocator);
    var chunk: [helper.max_chunk]helper.Frame = undefined;
    while (true) {
        const n = decoder.read(&chunk);
        if (n == 0) break;
        try all.appendSlice(testing.allocator, chunk[0..n]);
    }
    try testing.expectEqual(voice.duration_ms, all.items.len / 48);
    try testing.expectApproxEqAbs(176, @as(f32, @floatFromInt(helper.waves(all.items[2400..][0 .. rate * 4 / 10]))), 2);
    var peak: f32 = 0;
    for (all.items[2400..][0..9600]) |frame| peak = @max(peak, frame[0]);
    try testing.expectApproxEqAbs(0.25, peak, 0.05);
    // The silence is where it was.
    for (all.items[rate * 6 / 10 ..][0 .. rate * 3 / 10]) |frame| try expect(@abs(frame[0]) < 0.02);
}

test "a microphone that gives only silence is told apart, as is a click by mistake" {
    const silent, const state = try testRecord(.silent, 300);
    defer silent.leave();
    try testing.expectEqual(.silence, state);
    // Without the thread, which may get as much as it likes.
    const self = try zeroing_gpa.create(Recorder);
    self.* = .{ .input = .tone, .owners = .init(1) };
    defer self.release();
    try self.openEncoder();
    self.playTone();
    var frames: [packet]f32 = undefined;
    try testing.expectEqual(.too_short, try self.close(&frames, false));
}

test "a recording that nobody wants ends by itself, and so may the next ones" {
    for (0..10) |_| {
        const self = try start(.tone, "");
        self.leave();
        for (0..4000) |_| {
            if (threads.load(.acquire) == 0) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        } else return error.Timeout;
    }
}

test "the loudest part of a short recording fills its bars" {
    const bars = heights(&.{ 0.1, 0.2, 0.05 }, 0.2);
    try expect(bars[0] == 512 and bars[50] == 1024 and bars[99] == 256);
}
