//! Plays the sound of one clip: a helper process decodes it, and the default device plays it.
//!
//! Implements `MediaPlayer.MediaBackend`. A helper that crashes, hangs or talks nonsense costs the clip
//! and nothing else.
const std = @import("std");
const MediaPlayer = @import("MediaPlayer.zig");
const sandbox = @import("sandbox.zig");
const helper = @import("SoundHelper.zig");
const SystemClip = @import("SystemClip.zig");
const Sound = @This();
const Text = []const u8;
const MediaBackend = MediaPlayer.MediaBackend;
const Error = MediaBackend.Error;
const Frame = helper.Frame;
const Io = std.Io;

const per_ms = helper.rate / 1000;
const max_frames = MediaPlayer.max_duration_ms * per_ms;
/// 680 ms. A power of two.
const ring_frames = 1 << 15;

io: Io,
output: Output = .system,
/// The program to run as the helper instead of this one.
exe: ?Text = null,
/// How long the helper may take for a clip that it gets, and for one answer.
open_ms: u32 = 15_000,
answer_ms: u32 = 5_000,

/// Where the sound goes. `zatrix_device_open` has the same order.
pub const Output = enum(c_int) {
    system,
    /// Nowhere, but in its time.
    silent,
    /// Only to PulseAudio, or what speaks its protocol. For tests with a server of their own.
    pulse,
};

/// The sound must not move while a clip plays.
pub fn backend(self: *Sound) MediaBackend {
    return .{ .ctx = self, .vtable = &.{ .open = open, .step = step, .seek = seek, .output = setOutput, .position = position, .close = close } };
}

const Clip = struct {
    sound: *Sound,
    process: sandbox.Process,
    watchdog: Watchdog,
    speaker: *Speaker,
    playing: bool = false,
    /// Where the clip was last opened or sought, and how much was decoded from there.
    base: u64 = 0,
    decoded: u64 = 0,
    ended: bool = false,
    chunk: [helper.max_chunk]Frame = undefined,

    /// Sound is in `chunk` afterwards.
    fn ask(self: *Clip, request: helper.Request) !helper.Reply {
        self.watchdog.arm(self.sound.answer_ms);
        defer self.watchdog.disarm();
        try request.write(self.process.input());
        const reply: helper.Reply = try .read(self.process.output());
        if (reply.kind == .sound) {
            if (reply.value == 0 or reply.value > self.chunk.len) return error.Invalid;
            const frames = self.chunk[0..@intCast(reply.value)];
            try sandbox.readAll(self.process.output(), std.mem.sliceAsBytes(frames));
            for (frames) |*frame| for (frame) |*sample| {
                sample.* = if (std.math.isFinite(sample.*)) std.math.clamp(sample.*, -1, 1) else 0;
            };
        }
        return reply;
    }

    fn greet(self: *Clip, bytes: Text) !helper.Reply {
        self.watchdog.arm(self.sound.open_ms);
        defer self.watchdog.disarm();
        try helper.writeClip(self.process.input(), bytes);
        return helper.Reply.read(self.process.output());
    }

    /// The helper wipes its memory when it can read no more.
    fn endHelper(self: *Clip) void {
        self.watchdog.arm(Watchdog.grace_ms);
        self.process.closeInput(self.sound.io);
        while (sandbox.readAll(self.process.output(), std.mem.sliceAsBytes(self.chunk[0..1]))) |_| {} else |_| {}
        self.watchdog.stop();
        self.process.close(self.sound.io);
    }
};

fn open(ctx: ?*anyopaque, bytes: Text, cancel: *const MediaBackend.Cancel) Error!MediaBackend.Clip {
    const self: *Sound = @ptrCast(@alignCast(ctx.?));
    const clip = try std.heap.c_allocator.create(Clip);
    errdefer std.heap.c_allocator.destroy(clip);
    const speaker: *Speaker = try .create(self.output);
    errdefer speaker.release();
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = self.exe orelse sandbox.ownPath(self.io, &path) catch return error.Failed;
    clip.* = .{ .sound = self, .process = sandbox.Process.start(self.io, exe, helper.Kind.ofClip(bytes).flag()) catch return error.Failed, .watchdog = undefined, .speaker = speaker };
    clip.watchdog = .{ .io = self.io, .process = &clip.process, .cancel = cancel };
    clip.watchdog.start() catch {
        clip.process.close(self.io);
        return error.Failed;
    };
    errdefer clip.endHelper();
    const reply = clip.greet(bytes) catch return error.Failed;
    return switch (reply.kind) {
        .opened => .{ .handle = clip, .info = .{ .has_audio = true, .duration_ms = if (reply.value > max_frames) null else reply.value / per_ms } },
        .unsupported => error.Unsupported,
        else => error.Failed,
    };
}

fn step(_: ?*anyopaque, handle: *anyopaque, _: ?MediaBackend.Wanted) Error!MediaBackend.Step {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    var result: MediaBackend.Step = .idle;
    if (!clip.ended and clip.speaker.room() >= clip.chunk.len) {
        const reply = clip.ask(.{ .kind = .read }) catch return error.Failed;
        switch (reply.kind) {
            .sound => {
                clip.decoded += reply.value;
                if (clip.base + clip.decoded > max_frames) return error.Failed;
                clip.speaker.push(clip.chunk[0..@intCast(reply.value)]);
            },
            .end => {
                clip.ended = true;
                clip.speaker.last.store(true, .release);
            },
            else => return error.Failed,
        }
        result = .more;
    }
    if (clip.playing) {
        try clip.speaker.order(.play);
        try clip.speaker.check(clip.sound.io);
    }
    return if (clip.ended and clip.speaker.isHeard()) .{ .end = (clip.base + clip.decoded) / per_ms } else result;
}

fn seek(_: ?*anyopaque, handle: *anyopaque, ms: u64) Error!void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    try clip.speaker.order(.halt);
    if (!clip.speaker.settle(clip.sound.io, clip.watchdog.cancel, clip.sound.answer_ms)) return error.Failed;
    clip.speaker.reset();
    clip.base = ms * per_ms;
    clip.decoded = 0;
    clip.ended = false;
    const reply = clip.ask(.{ .kind = .seek, .value = clip.base }) catch return error.Failed;
    if (reply.kind != .sought) return error.Failed;
}

/// `step` starts the device, when there is something to hear.
fn setOutput(_: ?*anyopaque, handle: *anyopaque, value: MediaBackend.Output) void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    clip.playing = value.playing;
    // A failure shows when the clip goes on.
    if (!value.playing) clip.speaker.order(.halt) catch {};
    clip.speaker.volume.store(if (value.muted) 0 else value.volume, .release);
}

fn position(_: ?*anyopaque, handle: *anyopaque) u64 {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    return (clip.base + clip.speaker.played()) / per_ms;
}

fn close(_: ?*anyopaque, handle: *anyopaque) void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    clip.speaker.order(.close) catch {};
    clip.endHelper();
    // If the sound server hangs, the thread of the speaker stays behind with it.
    _ = clip.speaker.settle(clip.sound.io, null, Watchdog.grace_ms);
    clip.speaker.release();
    std.crypto.secureZero(Frame, &clip.chunk);
    std.heap.c_allocator.destroy(clip);
}

/// Kills a helper that does not answer in time, which ends the read or write that waits for it.
pub const Watchdog = struct {
    io: Io,
    process: *sandbox.Process,
    cancel: *const MediaBackend.Cancel,
    thread: std.Thread = undefined,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    /// Guarded by `mutex`. Null while nobody waits for the helper.
    left_ms: ?u32 = null,
    quit: bool = false,

    /// For a helper that is no longer needed.
    pub const grace_ms = 250;
    const tick_ms = 10;

    pub fn start(self: *Watchdog) !void {
        self.thread = try .spawn(.{}, run, .{self});
    }

    fn set(self: *Watchdog, left_ms: ?u32, quit: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.left_ms = left_ms;
        self.quit = quit;
        self.changed.signal(self.io);
    }

    pub fn arm(self: *Watchdog, ms: u32) void {
        self.set(ms, false);
    }

    pub fn disarm(self: *Watchdog) void {
        self.set(null, false);
    }

    pub fn stop(self: *Watchdog) void {
        self.set(null, true);
        self.thread.join();
    }

    fn run(self: *Watchdog) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.quit) {
            const left = self.left_ms orelse {
                self.changed.waitUncancelable(self.io, &self.mutex);
                continue;
            };
            if (left == 0) {
                self.process.kill();
                self.left_ms = null;
                continue;
            }
            self.changed.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(tick_ms), .clock = .awake } }) catch {
                // Nothing changed.
                self.left_ms = @min(left -| tick_ms, if (self.cancel.load(.acquire)) @as(u32, grace_ms) else left);
            };
        }
    }
};

const Device = opaque {};
extern fn zatrix_device_open(output: Output, fill: *const fn (*Speaker, [*]Frame, u32) callconv(.c) void, suspended: *const fn (*Speaker, c_int) callconv(.c) void, user: *Speaker) ?*Device;
extern fn zatrix_device_latency(self: *const Device) u32;
extern fn zatrix_device_start(self: *Device) c_int;
extern fn zatrix_device_stop(self: *Device) c_int;
extern fn zatrix_device_running(self: *const Device) c_int;
extern fn zatrix_device_close(self: *Device) void;

/// The sound device and what it plays next. The thread of the device takes frames out, the worker puts
/// them in. A sound server can keep any call waiting, so the speaker has a thread for these calls, and
/// the worker waits only as long as it likes. A thread that hangs may outlive the clip, the player and
/// the `Io` of the app, so it uses nothing of them.
const Speaker = struct {
    output: Output,
    /// The worker, and the thread once it runs. The last one wipes and frees.
    owners: std.atomic.Value(u32) = .init(1),

    // Orders of the worker.
    wanted: std.atomic.Value(Order) = .init(.halt),
    /// Counts orders. `done` follows when the thread has carried them out.
    asked: std.atomic.Value(u32) = .init(0),
    volume: std.atomic.Value(f32) = .init(1),

    // What the thread says.
    done: std.atomic.Value(u32) = .init(0),
    /// `device` is set and calls `fill`.
    running: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    device: ?*Device = null,
    latency: std.atomic.Value(u32) = .init(0),

    // What the device says.
    suspended: std.atomic.Value(bool) = .init(false),
    /// Goes up with each call of `fill`.
    fills: std.atomic.Value(u32) = .init(0),

    ring: [ring_frames]Frame = undefined,
    pushed: std.atomic.Value(u64) = .init(0),
    taken: std.atomic.Value(u64) = .init(0),
    /// Nothing comes after what is in the ring.
    last: std.atomic.Value(bool) = .init(false),
    /// Frames of silence after the last one, which push it out of the device.
    after: std.atomic.Value(u64) = .init(0),

    // Of `check`.
    seen_done: u32 = 0,
    seen_fills: u32 = 0,
    seen_ms: i64 = 0,
    waited_ms: i64 = 0,

    const Order = enum(u8) { halt, play, close };

    /// How many may hang before no clip plays any more.
    const max_threads = 3;
    var threads: std.atomic.Value(u32) = .init(0);

    /// A server may have to start first.
    const open_ms = 10_000;
    /// How long a device may take no frames, and how much longer after it started.
    const stall_ms = 2_000;
    const start_ms = 3_000;

    fn create(to: Output) error{OutOfMemory}!*Speaker {
        const self = try std.heap.c_allocator.create(Speaker);
        self.* = .{ .output = to };
        return self;
    }

    fn release(self: *Speaker) void {
        if (self.owners.fetchSub(1, .acq_rel) > 1) return;
        std.crypto.secureZero(Frame, &self.ring);
        std.heap.c_allocator.destroy(self);
    }

    /// Of no app, as only its futex is used.
    fn threadIo() Io {
        return Io.Threaded.global_single_threaded.io();
    }

    /// Returns at once.
    fn order(self: *Speaker, wanted: Order) Error!void {
        if (self.wanted.raw == wanted) return;
        if (self.asked.raw == 0) {
            // There is no thread, nor a device that could play.
            if (wanted != .play) return;
            if (threads.fetchAdd(1, .acq_rel) >= max_threads) {
                _ = threads.fetchSub(1, .acq_rel);
                return error.Failed;
            }
            _ = self.owners.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{}, run, .{self}) catch {
                _ = self.owners.fetchSub(1, .acq_rel);
                _ = threads.fetchSub(1, .acq_rel);
                return error.Failed;
            };
            thread.detach();
        }
        self.waited_ms = 0;
        self.wanted.store(wanted, .release);
        _ = self.asked.fetchAdd(1, .acq_rel);
        const io = threadIo();
        io.futexWake(u32, &self.asked.raw, 1);
    }

    fn isSettled(self: *const Speaker) bool {
        return self.done.load(.acquire) == self.asked.raw;
    }

    /// Waits until the thread has carried out all orders. False if it did not in time.
    fn settle(self: *const Speaker, io: Io, cancel: ?*const MediaBackend.Cancel, ms: u32) bool {
        const tick_ms = 2;
        var left = ms;
        while (!self.isSettled()) : (left -|= tick_ms) {
            if (left == 0) return false;
            if (cancel) |canceled| if (canceled.load(.acquire)) return false;
            io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
        }
        return true;
    }

    /// Fails when the device does not start or stops taking frames. The worker calls it often while the
    /// clip plays.
    fn check(self: *Speaker, io: Io) error{Failed}!void {
        const now = Io.Clock.awake.now(io).toMilliseconds();
        // A longer time means that the worker did not run, as when the computer sleeps.
        const passed = @min(now - self.seen_ms, 100);
        self.seen_ms = now;
        return self.pass(passed);
    }

    fn pass(self: *Speaker, ms: i64) error{Failed}!void {
        const settled = self.isSettled();
        if (self.failed.load(.acquire)) return error.Failed;
        self.waited_ms += ms;
        if (!settled) return if (self.waited_ms >= open_ms) error.Failed;
        const fills = self.fills.load(.acquire);
        if (self.seen_done != self.done.raw) {
            self.seen_done = self.done.raw;
            self.waited_ms = -start_ms;
        } else if (fills != self.seen_fills or self.isPaused()) self.waited_ms = 0;
        self.seen_fills = fills;
        if (self.waited_ms >= stall_ms) return error.Failed;
    }

    /// By the sound server, which will go on. A device that stopped for another reason will not, nor one
    /// whose server is gone, although that never says so.
    fn isPaused(self: *const Speaker) bool {
        return self.suspended.load(.acquire) and zatrix_device_running(self.device.?) != 0;
    }

    /// The thread.
    fn run(self: *Speaker) void {
        const io = threadIo();
        var handled: u32 = 0;
        while (true) {
            const asked = self.asked.load(.acquire);
            if (asked == handled) {
                io.futexWaitUncancelable(u32, &self.asked.raw, asked);
                continue;
            }
            const wanted = self.wanted.load(.acquire);
            switch (wanted) {
                .play => self.start(),
                .halt => self.halt(),
                .close => {
                    if (self.device) |device| zatrix_device_close(device);
                    _ = threads.fetchSub(1, .acq_rel);
                },
            }
            handled = asked;
            self.done.store(asked, .release);
            if (wanted == .close) return self.release();
        }
    }

    fn start(self: *Speaker) void {
        if (self.running.raw or self.failed.raw) return;
        self.device = self.device orelse zatrix_device_open(self.output, fill, setSuspended, self);
        const device = self.device orelse return self.failed.store(true, .release);
        // Opening can take so long that nobody wants it any more.
        if (self.wanted.load(.acquire) != .play) return;
        self.latency.store(zatrix_device_latency(device), .release);
        if (zatrix_device_start(device) == 0) return self.failed.store(true, .release);
        self.running.store(true, .release);
    }

    /// Afterwards `fill` runs no more.
    fn halt(self: *Speaker) void {
        if (!self.running.raw) return;
        self.running.store(false, .release);
        if (zatrix_device_stop(self.device.?) == 0) self.failed.store(true, .release);
    }

    fn room(self: *const Speaker) u64 {
        return ring_frames - (self.pushed.raw - self.taken.load(.acquire));
    }

    /// There has to be room.
    fn push(self: *Speaker, frames: []const Frame) void {
        const at: usize = @intCast(self.pushed.raw % ring_frames);
        const first: usize = @min(frames.len, ring_frames - at);
        @memcpy(self.ring[at..][0..first], frames[0..first]);
        @memcpy(self.ring[0 .. frames.len - first], frames[first..]);
        self.pushed.store(self.pushed.raw + frames.len, .release);
    }

    /// Runs on the thread of the device.
    fn fill(self: *Speaker, out: [*]Frame, count: u32) callconv(.c) void {
        defer _ = self.fills.fetchAdd(1, .acq_rel);
        // The order may still wait behind a call that hangs.
        if (self.wanted.load(.acquire) != .play) return @memset(out[0..count], .{ 0, 0 });
        // Before `pushed`, so that no frame can come between.
        const last = self.last.load(.acquire);
        const taken = self.taken.raw;
        const n: usize = @intCast(@min(count, self.pushed.load(.acquire) - taken));
        const volume = self.volume.load(.acquire);
        for (out[0..n], taken..) |*frame, at| {
            const from = self.ring[@intCast(at % ring_frames)];
            frame.* = .{ from[0] * volume, from[1] * volume };
        }
        @memset(out[n..count], .{ 0, 0 });
        self.taken.store(taken + n, .release);
        if (last) _ = self.after.fetchAdd(count - n, .acq_rel);
    }

    /// Runs on some thread of the device. A device that only stops says so too.
    fn setSuspended(self: *Speaker, suspended: c_int) callconv(.c) void {
        self.suspended.store(suspended != 0, .release);
    }

    /// Only while the thread has settled and nothing plays.
    fn reset(self: *Speaker) void {
        std.crypto.secureZero(Frame, &self.ring);
        self.pushed.raw = 0;
        self.taken.raw = 0;
        self.after.raw = 0;
        self.last.raw = false;
    }

    /// Frames that left the device too, as far as it says how many it holds.
    fn heard(self: *const Speaker) u64 {
        const taken = self.taken.load(.acquire);
        return @min(taken, taken + self.after.load(.acquire) -| self.latency.load(.acquire));
    }

    /// The same, and goes on in the silence after the last frame.
    fn played(self: *const Speaker) u64 {
        return self.taken.load(.acquire) + self.after.load(.acquire) -| self.latency.load(.acquire);
    }

    fn isHeard(self: *const Speaker) bool {
        return self.running.load(.acquire) and self.taken.load(.acquire) == self.pushed.raw and self.after.load(.acquire) >= self.latency.load(.acquire);
    }
};

const builtin = @import("builtin");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const tone = @embedFile("testdata/mono.ogg");

/// The real program. Null in `zig build test-fast`, which does not build it.
pub const test_helper: ?Text = @import("build_options").helper_exe;

/// The real program as the helper, and no sound device.
pub fn testSound() error{SkipZigTest}!Sound {
    return .{ .io = testing.io, .output = .silent, .exe = test_helper orelse return error.SkipZigTest };
}

const never: MediaBackend.Cancel = .init(false);

fn testOpen(sound: *Sound, bytes: Text) anyerror!*Clip {
    const opened = try open(sound, bytes, &never);
    return @ptrCast(@alignCast(opened.handle));
}

/// GDK-PixBuf keeps the sandbox of its last picture for half a minute.
fn isPictureSandbox(name: Text) bool {
    return std.mem.eql(u8, name, "bwrap") or std.mem.startsWith(u8, name, "glycin");
}

/// No helper runs any more, nor waits to be reaped.
pub fn expectNoHelper() !void {
    if (builtin.os.tag == .windows) return;
    if (builtin.os.tag != .linux) return expectEqual(-1, std.c.waitpid(-1, null, std.c.W.NOHANG));
    var proc = try Io.Dir.openDirAbsolute(testing.io, "/proc", .{ .iterate = true });
    defer proc.close(testing.io);
    var all = proc.iterate();
    while (try all.next(testing.io)) |entry| {
        if (!std.ascii.isDigit(entry.name[0])) continue;
        var path: [64]u8 = undefined;
        var buffer: [1024]u8 = undefined;
        // It may have ended since, which no child of ours does before it is reaped.
        const stat = proc.readFile(testing.io, try std.fmt.bufPrint(&path, "{s}/stat", .{entry.name}), &buffer) catch continue;
        const name = stat[std.mem.findScalar(u8, stat, '(').? + 1 .. std.mem.findScalarLast(u8, stat, ')').?];
        var fields = std.mem.tokenizeScalar(u8, stat[std.mem.findScalarLast(u8, stat, ')').? + 1 ..], ' ');
        _ = fields.next();
        if (try std.fmt.parseInt(std.c.pid_t, fields.next().?, 10) != std.c.getpid()) continue;
        if (isPictureSandbox(name)) continue;
        std.debug.print("left: {s}\n", .{stat});
        return error.HelperLeft;
    }
}

test "the helper decodes what this process would" {
    const wav = helper.testWav(20_000);
    for ([_]Text{ &wav, tone, @embedFile("testdata/stereo.ogg"), @embedFile("testdata/tone.flac"), @embedFile("testdata/tone.mp3") }) |bytes| {
        var sound = try testSound();
        const clip = try testOpen(&sound, bytes);
        defer close(null, clip);
        const decoder: helper.Decoder = try .open(testing.allocator, bytes);
        defer decoder.close(testing.allocator);
        for (0..2) |_| {
            var wanted: [helper.max_chunk]Frame = undefined;
            while (true) {
                const reply = try clip.ask(.{ .kind = .read });
                const n = decoder.read(&wanted);
                if (n == 0) {
                    try expectEqual(.end, reply.kind);
                    break;
                }
                try expectEqual(n, reply.value);
                for (wanted[0..n], clip.chunk[0..n]) |a, b| try testing.expectEqualSlices(f32, &.{ std.math.clamp(a[0], -1, 1), std.math.clamp(a[1], -1, 1) }, &b);
            }
            try expectEqual(.sought, (try clip.ask(.{ .kind = .seek, .value = 10_000 })).kind);
            try decoder.seek(10_000);
        }
    }
    try expectNoHelper();
}

/// Opens a clip that needs the decoder of the system. Only CI promises one.
pub fn openAac(sound: *Sound, bytes: Text) anyerror!*Clip {
    return testOpen(sound, bytes) catch |err| {
        return if (err == error.Unsupported and !@import("build_options").require_decoders) error.SkipZigTest else err;
    };
}

fn readRest(clip: *Clip) ![]Frame {
    var all: std.ArrayList(Frame) = .empty;
    errdefer all.deinit(testing.allocator);
    while (true) {
        const reply = try clip.ask(.{ .kind = .read });
        if (reply.kind == .end) return all.toOwnedSlice(testing.allocator);
        try expectEqual(.sound, reply.kind);
        try all.appendSlice(testing.allocator, clip.chunk[0..@intCast(reply.value)]);
    }
}

test "AAC has its tone, speed and length, and after a jump comes the sound of that time" {
    for ([_]struct { bytes: Text, seconds: usize }{
        .{ .bytes = @embedFile("testdata/tone.m4a"), .seconds = 1 },
        // It has no index, so nothing but reading it again finds a time.
        .{ .bytes = @embedFile("testdata/fragments.m4a"), .seconds = 4 },
    }) |file| {
        errdefer std.debug.print("{d} seconds\n", .{file.seconds});
        var sound = try testSound();
        close(null, try openAac(&sound, file.bytes));
        const opened = try open(&sound, file.bytes, &never);
        const clip: *Clip = @ptrCast(@alignCast(opened.handle));
        defer close(null, clip);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(file.seconds * 1000)), @as(f64, @floatFromInt(opened.info.duration_ms.?)), 50);
        const all = try readRest(clip);
        defer testing.allocator.free(all);
        // The encoder fills its last packet.
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(file.seconds * helper.rate)), @as(f64, @floatFromInt(all.len)), 2200);
        // After the noise that the encoder makes of the beginning.
        try testing.expectApproxEqAbs(400, @as(f64, @floatFromInt(helper.waves(all[helper.rate / 10 ..][0 .. helper.rate * 8 / 10]))), 1);
        var loudest: f32 = 0;
        for (all) |frame| loudest = @max(loudest, frame[0]);
        try expect(loudest > 0.05 and loudest < 0.5);
        for ([_]usize{ all.len / 2, all.len / 5, 0, all.len - 3000, all.len, 777 }) |target| {
            errdefer std.debug.print("to {d} of {d}\n", .{ target, all.len });
            try expectEqual(.sought, (try clip.ask(.{ .kind = .seek, .value = target })).kind);
            const rest = try readRest(clip);
            defer testing.allocator.free(rest);
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(all.len - target)), @as(f64, @floatFromInt(rest.len)), 64);
            var difference: f32 = 0;
            // The end depends on what the resampler still held.
            for (0..@min(rest.len, all.len - target) -| 64) |i| difference = @max(difference, @abs(rest[i][0] - all[target + i][0]));
            try expect(difference < loudest / 5);
        }
        // Far behind the end, as in a clip of hours.
        for ([_]u64{ 3 * 3600 * helper.rate, std.math.maxInt(u64) }) |target| {
            try expectEqual(.sought, (try clip.ask(.{ .kind = .seek, .value = target })).kind);
            try expectEqual(.end, (try clip.ask(.{ .kind = .read })).kind);
        }
    }
    try expectNoHelper();
}

test "an MP4 file without a sound to decode is unsupported" {
    const m4a = @embedFile("testdata/tone.m4a");
    var sound = try testSound();
    // It begins like one, and that is all.
    try testing.expectError(error.Unsupported, testOpen(&sound, "\x00\x00\x00\x14ftypM4A \x00\x00\x00\x00M4A "));
    try testing.expectError(error.Unsupported, testOpen(&sound, m4a[0 .. m4a.len / 2]));
    try expectNoHelper();
}

test "each channel of AAC comes from its side" {
    var sound = try testSound();
    const clip = try openAac(&sound, @embedFile("testdata/left.m4a"));
    defer close(null, clip);
    const all = try readRest(clip);
    defer testing.allocator.free(all);
    var loudest: Frame = .{ 0, 0 };
    for (all) |frame| for (&loudest, frame) |*most, value| {
        most.* = @max(most.*, @abs(value));
    };
    try expect(loudest[0] > 0.05 and loudest[1] < loudest[0] / 20);
}

test "without the library or a decoder, an MP4 file is unsupported" {
    if (builtin.os.tag != .linux) return;
    const m4a = @embedFile("testdata/tone.m4a");
    var sound = try testSound();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var here_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const here = here_buffer[0..try tmp.dir.realPath(testing.io, &here_buffer)];
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = path[0..try Io.Dir.cwd().realPathFile(testing.io, sound.exe.?, &path)];
    const script = try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\nLD_LIBRARY_PATH='{s}' exec '{s}' \"$@\"\n", .{ here, exe });
    defer testing.allocator.free(script);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "helper", .data = script, .flags = .{ .permissions = .executable_file } });
    const wrapped = try std.fmt.allocPrint(testing.allocator, "{s}/helper", .{here});
    defer testing.allocator.free(wrapped);
    sound.exe = wrapped;

    // The loader takes this file for the library, and it is none.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "libgstreamer-1.0.so.0", .data = "" });
    try testing.expectError(error.Unsupported, testOpen(&sound, m4a));
    // Other sound does not need it.
    close(null, try testOpen(&sound, tone));

    try tmp.dir.deleteFile(testing.io, "libgstreamer-1.0.so.0");
    var folder: [Io.Dir.max_path_bytes]u8 = undefined;
    if (SystemClip.pluginFolder(&folder)) |plugins| {
        // All there is but a decoder.
        try tmp.dir.createDir(testing.io, "gstreamer-1.0", .default_dir);
        const lib = std.fs.path.dirname(plugins).?;
        for ([_]Text{ "libgstreamer-1.0.so.0", "gstreamer-1.0/libgstisomp4.so", "gstreamer-1.0/libgstaudioconvert.so", "gstreamer-1.0/libgstaudioresample.so" }) |name| {
            const target = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ lib, name });
            defer testing.allocator.free(target);
            try tmp.dir.symLink(testing.io, target, name, .{});
        }
        try testing.expectError(error.Unsupported, testOpen(&sound, m4a));
    } else if (@import("build_options").require_decoders) return error.NoGStreamer;
    try expectNoHelper();
}

/// The entry of the first track that says "in this file" gets a location instead.
pub fn pointElsewhere(source: Text, location: Text) ![]u8 {
    const end = std.mem.find(u8, source, "url ").? + 8;
    const file = try std.mem.concat(testing.allocator, u8, &.{ source[0..end], location, "\x00", source[end..] });
    file[end - 1] = 0;
    for ([_]Text{ "moov", "trak", "mdia", "minf", "dinf", "dref", "url " }) |name| {
        const size = file[std.mem.find(u8, file, name).? - 4 ..][0..4];
        std.mem.writeInt(u32, size, std.mem.readInt(u32, size, .big) + @as(u32, @intCast(location.len + 1)), .big);
    }
    return file;
}

test "an MP4 file that points to another file or an address brings nothing of it" {
    const source = @embedFile("testdata/tone.m4a");
    var sound = try testSound();
    close(null, try openAac(&sound, source));
    for ([_]Text{ "file:///etc/passwd", "http://127.0.0.1:9/a.m4a" }) |location| {
        errdefer std.debug.print("{s}\n", .{location});
        const file = try pointElsewhere(source, location);
        defer testing.allocator.free(file);
        const clip = testOpen(&sound, file) catch |err| {
            try expectEqual(error.Unsupported, err);
            continue;
        };
        defer close(null, clip);
        // The demuxer may ignore the location. What it plays then is the clip itself.
        const all = try readRest(clip);
        defer testing.allocator.free(all);
        try testing.expectApproxEqAbs(400, @as(f64, @floatFromInt(helper.waves(all[helper.rate / 10 ..][0 .. helper.rate * 8 / 10]))), 1);
    }
    try expectNoHelper();
}

test "a damaged MP4 file ends no helper before its time" {
    const source = @embedFile("testdata/tone.m4a");
    var sound = try testSound();
    close(null, try openAac(&sound, source));
    // Always the same files, as the decoders are not ours.
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..@max(1, @import("build_options").fuzz_rounds / 15)) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var file = source.*;
        // The index is at the end, and most of the parser works on it.
        const index = std.mem.find(u8, &file, "moov").? - 4;
        for (0..r.intRangeAtMost(usize, 1, 12)) |_| {
            const at = if (r.boolean()) r.intRangeLessThan(usize, index, file.len) else r.uintLessThan(usize, file.len);
            // It still is an MP4 file for the app.
            if (at >= 12) file[at] = if (r.boolean()) r.int(u8) else file[at] ^ @as(u8, 1) << r.int(u3);
        }
        const clip = testOpen(&sound, &file) catch |err| {
            try expectEqual(error.Unsupported, err);
            continue;
        };
        defer close(null, clip);
        for (0..40) |_| if ((try clip.ask(.{ .kind = .read })).kind == .end) break;
        try expectEqual(.sought, (try clip.ask(.{ .kind = .seek, .value = r.uintLessThan(u64, helper.rate) })).kind);
        _ = try clip.ask(.{ .kind = .read });
    }
    try expectNoHelper();
}

test "what is no sound is unsupported" {
    var sound = try testSound();
    try testing.expectError(error.Unsupported, testOpen(&sound, "GIF89a, not a sound at all"));
    try testing.expectError(error.Unsupported, testOpen(&sound, "OggS"));
    try expectNoHelper();
}

test "the helper has a sandbox and none of the open files" {
    if (builtin.os.tag != .linux) return;
    try expectLocked(testOpen, tone);
    try expectLocked(openAac, @embedFile("testdata/tone.m4a"));
}

fn expectLocked(openClip: *const fn (*Sound, Text) anyerror!*Clip, bytes: Text) !void {
    // Survives the start of another program, as files of careless libraries do.
    var pipe: [2]c_int = undefined;
    try expectEqual(0, std.c.pipe(&pipe));
    defer _ = std.c.close(pipe[0]);
    var sound = try testSound();
    const clip = try openClip(&sound, bytes);
    defer close(null, clip);
    _ = std.c.close(pipe[1]);
    var byte: [1]u8 = undefined;
    try expectEqual(0, std.c.read(pipe[0], &byte, 1));
    try expectSandbox(&clip.process);
}

pub fn expectSandbox(process: *const sandbox.Process) !void {
    var path: [64]u8 = undefined;
    var buffer: [8192]u8 = undefined;
    const status = try Io.Dir.cwd().readFile(testing.io, try std.fmt.bufPrint(&path, "/proc/{d}/status", .{process.child.id.?}), &buffer);
    try expect(std.mem.find(u8, status, "NoNewPrivs:\t1\n") != null);
    try expect(std.mem.find(u8, status, "Seccomp:\t2\n") != null);
    const limits = try Io.Dir.cwd().readFile(testing.io, try std.fmt.bufPrint(&path, "/proc/{d}/limits", .{process.child.id.?}), &buffer);
    const cpu = limits[std.mem.find(u8, limits, "Max cpu time").? + 12 ..];
    var values = std.mem.tokenizeScalar(u8, cpu, ' ');
    for (0..2) |_| try testing.expectEqualStrings("7200", values.next().?);
}

test "a bad helper costs the clip and little time" {
    if (builtin.os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // One that ends before it has the clip, 8 bytes of length and 4 more, fails too early.
    const opened = "head -c 12 >/dev/null\nprintf '\\1\\100\\0\\0\\0\\0\\0\\0\\0'\n";
    for ([_]struct { opens: bool, script: Text }{
        .{ .opens = false, .script = "exit 0" },
        .{ .opens = false, .script = "exec sleep 60" },
        .{ .opens = false, .script = "printf '\\1'; exec sleep 60" },
        .{ .opens = false, .script = "while :; do :; done" },
        .{ .opens = false, .script = "trap '' TERM; exec >&-; while :; do sleep 1; done" },
        .{ .opens = false, .script = "while :; do echo nonsense; done" },
        .{ .opens = false, .script = "printf '\\4\\0\\0\\0\\0\\0\\0\\0\\0'; exec sleep 60" },
        // It gets no environment.
        .{ .opens = true, .script = "[ -z \"$HOME$USER\" ] || exit 1\n" ++ opened },
        .{ .opens = true, .script = opened ++ "exec sleep 60" },
        .{ .opens = true, .script = opened ++ "kill -SEGV $$" },
        .{ .opens = true, .script = opened ++ "while :; do echo nonsense; done" },
        // More than a chunk, none, less than it said, and an answer to another request.
        .{ .opens = true, .script = opened ++ "printf '\\3\\1\\20\\0\\0\\0\\0\\0\\0'; exec cat /dev/zero" },
        .{ .opens = true, .script = opened ++ "printf '\\3\\0\\0\\0\\0\\0\\0\\0\\0'; exec cat /dev/zero" },
        .{ .opens = true, .script = opened ++ "printf '\\3\\2\\0\\0\\0\\0\\0\\0\\0half'; exec sleep 60" },
        .{ .opens = true, .script = opened ++ "printf '\\5\\0\\0\\0\\0\\0\\0\\0\\0'; exec sleep 60" },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var name: [8]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "{d}", .{index});
        var script: [512]u8 = undefined;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = try std.fmt.bufPrint(&script, "#!/bin/sh\n{s}\n", .{case.script}), .flags = .{ .permissions = .executable_file } });
        var path: [128]u8 = undefined;
        var sound = try testSound();
        sound.exe = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, file });
        sound.open_ms = if (case.opens) 5000 else 100;
        sound.answer_ms = 100;
        const begin = Io.Clock.awake.now(testing.io);
        if (case.opens) {
            const clip = try testOpen(&sound, "clip");
            defer close(null, clip);
            try testing.expectError(error.Failed, step(null, clip, null));
        } else try testing.expectError(error.Failed, testOpen(&sound, "clip"));
        try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 3000);
        try expectNoHelper();
    }
}

test "samples that are no numbers are silent" {
    if (builtin.os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Not a number, infinity, 2 and 0.5.
    const script = "#!/bin/sh\nprintf '\\1\\0\\0\\0\\0\\0\\0\\0\\0'\nprintf '\\3\\2\\0\\0\\0\\0\\0\\0\\0\\0\\0\\300\\177\\0\\0\\200\\177\\0\\0\\0\\100\\0\\0\\0\\77'\nexec sleep 60\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "helper", .data = script, .flags = .{ .permissions = .executable_file } });
    var path: [128]u8 = undefined;
    var sound = try testSound();
    sound.exe = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/helper", .{&tmp.sub_path});
    const clip = try testOpen(&sound, "clip");
    defer close(null, clip);
    try expectEqual(helper.Reply{ .kind = .sound, .value = 2 }, try clip.ask(.{ .kind = .read }));
    try testing.expectEqualSlices(Frame, &.{ .{ 0, 0 }, .{ 1, 0.5 } }, clip.chunk[0..2]);
}

test "what the speaker held is wiped" {
    var speaker: Speaker = .{ .output = .silent };
    speaker.push(&.{ .{ 1, 1 }, .{ 0.5, 0.5 } });
    speaker.reset();
    for (speaker.ring[0..2]) |frame| try expectEqual(Frame{ 0, 0 }, frame);
}

test "a device that wakes up after the clip was stopped plays nothing of it" {
    var speaker: Speaker = .{ .output = .silent, .wanted = .init(.play) };
    speaker.push(&.{ .{ 1, 1 }, .{ 0.5, 0.5 }, .{ 0.25, 0.25 } });
    var out: [1]Frame = undefined;
    speaker.fill(&out, 1);
    try expectEqual(Frame{ 1, 1 }, out[0]);
    for ([_]Speaker.Order{ .halt, .close }) |order| {
        // The thread hangs in a call, so only the order is there.
        speaker.wanted.raw = order;
        speaker.fill(&out, 1);
        try expectEqual(Frame{ 0, 0 }, out[0]);
        try expectEqual(1, speaker.taken.raw);
    }
    speaker.wanted.raw = .play;
    speaker.fill(&out, 1);
    try expectEqual(Frame{ 0.5, 0.5 }, out[0]);
}

test "the speaker plays the ring in order and then silence" {
    var speaker: Speaker = .{ .output = .silent, .latency = .init(4), .wanted = .init(.play) };
    speaker.reset();
    var next: f32 = 0;
    var heard_next: f32 = 0;
    var out: [3000]Frame = undefined;
    for (0..40) |_| {
        var chunk: [2500]Frame = undefined;
        for (&chunk) |*frame| {
            frame.* = .{ next, -next };
            next += 1;
        }
        try expect(speaker.room() >= chunk.len);
        speaker.push(&chunk);
        while (speaker.pushed.raw - speaker.taken.raw >= 700) {
            speaker.fill(&out, 700);
            for (out[0..700]) |frame| {
                try expectEqual(Frame{ heard_next, -heard_next }, frame);
                heard_next += 1;
            }
        }
    }
    speaker.running.raw = true;
    speaker.last.raw = true;
    const rest: u32 = @intCast(speaker.pushed.raw - speaker.taken.raw);
    speaker.fill(&out, rest + 2);
    try expectEqual(Frame{ 0, 0 }, out[rest]);
    try expect(!speaker.isHeard());
    try expectEqual(speaker.taken.raw - 2, speaker.heard());
    speaker.fill(&out, 2);
    try expect(speaker.isHeard());
}

test "a device that takes nothing fails, but not while the server pauses it" {
    const speaker: *Speaker = try .create(.silent);
    defer speaker.release();
    try speaker.order(.play);
    defer {
        speaker.order(.close) catch {};
        expect(speaker.settle(testing.io, null, 5000)) catch @panic("the speaker hangs");
    }
    try expect(speaker.settle(testing.io, null, 5000));
    const io = testing.io;
    for (0..100) |_| {
        try speaker.check(io);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    // The null device goes on by itself, so from here on its calls count as seen.
    const still = struct {
        fn pass(self: *Speaker, ms: i64) !void {
            self.seen_fills = self.fills.load(.acquire);
            while (true) {
                try self.pass(ms);
                // Unless one came in between.
                if (self.waited_ms != 0 or self.suspended.raw) return;
            }
        }
    }.pass;
    speaker.setSuspended(1);
    for (0..100) |_| try still(speaker, 100);
    speaker.setSuspended(0);
    for (0..18) |_| try still(speaker, 100);
    try testing.expectError(error.Failed, for (0..20) |_| {
        still(speaker, 100) catch |err| break err;
    });
}

test "a sound server that never answers holds nobody up" {
    if (builtin.os.tag != .linux) return;
    var lib = std.DynLib.open("libpulse.so.0") catch return error.SkipZigTest;
    lib.close();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    };
    var path: [128]u8 = undefined;
    const server = try std.fmt.bufPrintSentinel(&path, "unix:.zig-cache/tmp/{s}/pulse", .{&tmp.sub_path}, 0);
    // The library reads nothing of the user, nor writes there.
    for ([_][2][*:0]const u8{ .{ "PULSE_SERVER", server }, .{ "PULSE_COOKIE", "/dev/null" }, .{ "PULSE_CLIENTCONFIG", "/dev/null" }, .{ "PULSE_RUNTIME_PATH", "/dev/null" } }) |variable| {
        try expectEqual(0, c.setenv(variable[0], variable[1], 1));
    }
    var address: std.c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(address.path[0 .. server.len - 5], server[5..]);
    const listener = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    try expect(listener >= 0);
    var open_listener = true;
    defer if (open_listener) {
        _ = std.c.close(listener);
    };
    try expectEqual(0, std.c.bind(listener, @ptrCast(&address), @sizeOf(std.c.sockaddr.un)));
    try expectEqual(0, std.c.listen(listener, 16));

    var rig: Rig = .{ .sound = try testSound() };
    rig.sound.output = .pulse;
    rig.start();
    defer rig.player.deinit();
    for (0..Speaker.max_threads) |i| {
        try rig.play(i, tone);
        try rig.until(.playing, 0);
        try Io.sleep(testing.io, .fromMilliseconds(100), .awake);
        const begin = Io.Clock.awake.now(testing.io);
        rig.player.shutdown();
        try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 2500);
        try expectNoHelper();
        try expectEqual(i + 1, Speaker.threads.load(.acquire));
    }
    // No more threads can hang, so this one fails at once.
    try rig.play(9, tone);
    try rig.until(.failed, 0);
    try expectEqual(Speaker.max_threads, Speaker.threads.load(.acquire));
    // The calls return when the server is gone, and the threads go too.
    _ = std.c.close(listener);
    open_listener = false;
    for (0..500) |_| {
        if (Speaker.threads.load(.acquire) == 0) break;
        try Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    } else return error.Timeout;
    rig.sound.output = .silent;
    try rig.play(10, tone);
    try rig.until(.playing, 50);
}

/// The player with this backend, in real time.
const Rig = struct {
    sound: Sound,
    player: MediaPlayer = .{ .io = testing.io },

    fn start(self: *Rig) void {
        self.player.backend = self.sound.backend();
    }

    fn play(self: *Rig, clip: u64, bytes: Text) !void {
        self.player.request(clip);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const copy = try arena.allocator().dupe(u8, bytes);
        self.player.load(clip, arena, copy);
    }

    fn update(self: *Rig) MediaPlayer.Snapshot {
        self.player.update(@intCast(Io.Clock.awake.now(testing.io).nanoseconds), true, true);
        return self.player.snapshot(self.player.clip orelse 0);
    }

    /// Until the clip is in this state and at least there.
    fn until(self: *Rig, state: MediaPlayer.State, ms: u64) !void {
        for (0..2000) |_| {
            const now = self.update();
            if (now.state == state and now.position_ms >= ms) return;
            try Io.sleep(testing.io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("still {t} at {d}\n", .{ self.update().state, self.update().position_ms });
        return error.Timeout;
    }
};

test "a voice message plays, halts, jumps and ends" {
    var rig: Rig = .{ .sound = try testSound() };
    rig.start();
    defer rig.player.deinit();
    try rig.play(1, tone);
    try rig.until(.playing, 100);
    try expectEqual(1000, rig.update().duration_ms);
    rig.player.setPlaying(false);
    try rig.until(.paused, 100);
    try Io.sleep(testing.io, .fromMilliseconds(50), .awake);
    const halted = rig.update().position_ms;
    try Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    try expectEqual(halted, rig.update().position_ms);
    try expect(halted < 950);
    rig.player.seek(800);
    rig.player.setPlaying(true);
    const begin = Io.Clock.awake.now(testing.io);
    try rig.until(.ended, 1000);
    try expect(begin.untilNow(testing.io, .awake).toMilliseconds() >= 150);
    // Once more from the beginning.
    rig.player.setPlaying(true);
    try rig.until(.playing, 50);
    try expect(rig.update().position_ms < 950);
}

test "leaving a clip while it plays leaves nothing behind" {
    for ([_]enum { other_room, sign_out, shutdown }{ .other_room, .sign_out, .shutdown }) |how| {
        var rig: Rig = .{ .sound = try testSound() };
        rig.start();
        defer rig.player.deinit();
        try rig.play(1, tone);
        try rig.until(.playing, 50);
        const begin = Io.Clock.awake.now(testing.io);
        switch (how) {
            .other_room => {
                try rig.play(2, @embedFile("testdata/stereo.ogg"));
                try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 500);
                try rig.until(.playing, 50);
                try expectEqual(500, rig.update().duration_ms);
            },
            .sign_out => {
                rig.player.stop();
                try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 500);
            },
            .shutdown => {},
        }
        rig.player.shutdown();
        try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 3000);
        try expectNoHelper();
    }
}

test "a helper that is killed or hangs in the middle of a clip never holds the window" {
    if (builtin.os.tag == .windows) return;
    for ([_]std.posix.SIG{ .KILL, .STOP }) |signal| {
        var rig: Rig = .{ .sound = try testSound() };
        rig.sound.answer_ms = 200;
        rig.start();
        defer rig.player.deinit();
        const long = helper.testWav(3 * helper.rate);
        try rig.play(1, &long);
        try rig.until(.playing, 50);
        try std.posix.kill(try childOf(std.c.getpid()), signal);
        var slowest: i64 = 0;
        for (0..1000) |_| {
            const begin = Io.Clock.awake.now(testing.io);
            const state = rig.update().state;
            slowest = @max(slowest, begin.untilNow(testing.io, .awake).toMilliseconds());
            if (state == .failed) break;
            try Io.sleep(testing.io, .fromMilliseconds(5), .awake);
        } else return error.Timeout;
        try expect(slowest < 250);
        try rig.play(2, tone);
        try rig.until(.playing, 50);
        rig.player.shutdown();
        try expectNoHelper();
    }
}

test "shutdown does not wait for a helper that hangs" {
    if (builtin.os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "helper", .data = "#!/bin/sh\nexec sleep 60\n", .flags = .{ .permissions = .executable_file } });
    var path: [128]u8 = undefined;
    var rig: Rig = .{ .sound = try testSound() };
    rig.sound.exe = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/helper", .{&tmp.sub_path});
    rig.start();
    defer rig.player.deinit();
    try rig.play(1, tone);
    try Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    try expectEqual(.loading, rig.update().state);
    const begin = Io.Clock.awake.now(testing.io);
    rig.player.shutdown();
    try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 2000);
    try expectNoHelper();
}

/// The helper of this process that runs, not one that ended and nobody reaped.
fn childOf(pid: std.posix.pid_t) !std.posix.pid_t {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try Io.Dir.openDirAbsolute(testing.io, "/proc", .{ .iterate = true });
    defer dir.close(testing.io);
    var iter = dir.iterate();
    while (try iter.next(testing.io)) |entry| {
        const child = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        var path: [32]u8 = undefined;
        var buffer: [512]u8 = undefined;
        const stat = dir.readFile(testing.io, try std.fmt.bufPrint(&path, "{d}/stat", .{child}), &buffer) catch continue;
        // The name may hold anything, so it ends at the last parenthesis. The state and the parent follow.
        const name_end = std.mem.findScalarLast(u8, stat, ')') orelse continue;
        const name = stat[(std.mem.findScalar(u8, stat, '(') orelse continue) + 1 .. name_end];
        var fields = std.mem.tokenizeScalar(u8, stat[name_end + 1 ..], ' ');
        const state = fields.next() orelse continue;
        if (try std.fmt.parseInt(std.posix.pid_t, fields.next() orelse continue, 10) != pid) continue;
        if (std.mem.eql(u8, state, "Z") or isPictureSandbox(name)) continue;
        return child;
    }
    return error.NoChild;
}
