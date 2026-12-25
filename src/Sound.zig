//! Plays the sound of one clip: a helper process decodes it, and the default device plays it.
//!
//! Implements `MediaPlayer.MediaBackend`. A helper that crashes, hangs or talks nonsense costs the clip
//! and nothing else.
const std = @import("std");
const MediaPlayer = @import("MediaPlayer.zig");
const sandbox = @import("sandbox.zig");
const helper = @import("SoundHelper.zig");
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
/// Keeps the time without a real device.
silent: bool = false,
/// The program to run as the helper instead of this one.
exe: ?Text = null,
/// How long the helper may take for a clip that it gets, and for one answer.
open_ms: u32 = 15_000,
answer_ms: u32 = 5_000,

/// The sound must not move while a clip plays.
pub fn backend(self: *Sound) MediaBackend {
    return .{ .ctx = self, .vtable = &.{ .open = open, .step = step, .seek = seek, .output = output, .position = position, .close = close } };
}

const Clip = struct {
    sound: *Sound,
    process: sandbox.Process,
    watchdog: Watchdog,
    speaker: Speaker = .{},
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
        var size: [8]u8 = undefined;
        std.mem.writeInt(u64, &size, bytes.len, .little);
        try sandbox.writeAll(self.process.input(), &size);
        try sandbox.writeAll(self.process.input(), bytes);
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
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = self.exe orelse sandbox.ownPath(self.io, &path) catch return error.Failed;
    clip.* = .{ .sound = self, .process = sandbox.Process.start(self.io, exe, helper.flag) catch return error.Failed, .watchdog = undefined };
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

fn step(_: ?*anyopaque, handle: *anyopaque, _: bool) Error!MediaBackend.Step {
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
    if (clip.playing) try clip.speaker.start(clip.sound.silent);
    if (clip.speaker.lost.load(.acquire)) return error.Failed;
    return if (clip.ended and clip.speaker.isHeard()) .{ .end = (clip.base + clip.decoded) / per_ms } else result;
}

fn seek(_: ?*anyopaque, handle: *anyopaque, ms: u64) Error!void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    clip.speaker.stop();
    clip.speaker.reset();
    clip.base = ms * per_ms;
    clip.decoded = 0;
    clip.ended = false;
    const reply = clip.ask(.{ .kind = .seek, .value = clip.base }) catch return error.Failed;
    if (reply.kind != .sought) return error.Failed;
}

/// `step` starts the device, when there is something to hear.
fn output(_: ?*anyopaque, handle: *anyopaque, value: MediaBackend.Output) void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    clip.playing = value.playing;
    if (!value.playing) clip.speaker.stop();
    clip.speaker.setVolume(if (value.muted) 0 else value.volume);
}

fn position(_: ?*anyopaque, handle: *anyopaque) u64 {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    return (clip.base + clip.speaker.heard()) / per_ms;
}

fn close(_: ?*anyopaque, handle: *anyopaque) void {
    const clip: *Clip = @ptrCast(@alignCast(handle));
    clip.speaker.close();
    clip.endHelper();
    std.crypto.secureZero(Frame, &clip.chunk);
    std.heap.c_allocator.destroy(clip);
}

/// Kills a helper that does not answer in time, which ends the read or write that waits for it.
const Watchdog = struct {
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
    const grace_ms = 250;
    const tick_ms = 10;

    fn start(self: *Watchdog) !void {
        self.thread = try .spawn(.{}, run, .{self});
    }

    fn set(self: *Watchdog, left_ms: ?u32, quit: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.left_ms = left_ms;
        self.quit = quit;
        self.changed.signal(self.io);
    }

    fn arm(self: *Watchdog, ms: u32) void {
        self.set(ms, false);
    }

    fn disarm(self: *Watchdog) void {
        self.set(null, false);
    }

    fn stop(self: *Watchdog) void {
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
extern fn zatrix_device_open(silent: c_int, fill: *const fn (*Speaker, [*]Frame, u32) callconv(.c) void, stopped: *const fn (*Speaker) callconv(.c) void, user: *Speaker) ?*Device;
extern fn zatrix_device_latency(self: *const Device) u32;
extern fn zatrix_device_start(self: *Device) c_int;
extern fn zatrix_device_stop(self: *Device) c_int;
extern fn zatrix_device_volume(self: *Device, volume: f32) void;
extern fn zatrix_device_close(self: *Device) void;

/// The sound device and what it plays next. The thread of the device takes frames out, the worker puts
/// them in.
const Speaker = struct {
    device: ?*Device = null,
    latency: u32 = 0,
    volume: f32 = 1,
    ring: [ring_frames]Frame = undefined,
    pushed: std.atomic.Value(u64) = .init(0),
    taken: std.atomic.Value(u64) = .init(0),
    /// Nothing comes after what is in the ring.
    last: std.atomic.Value(bool) = .init(false),
    /// Frames of silence after the last one, which push it out of the device.
    after: std.atomic.Value(u64) = .init(0),
    running: std.atomic.Value(bool) = .init(false),
    /// The device went away.
    lost: std.atomic.Value(bool) = .init(false),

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
        // Before `pushed`, so that no frame can come between.
        const last = self.last.load(.acquire);
        const taken = self.taken.raw;
        const n: usize = @intCast(@min(count, self.pushed.load(.acquire) - taken));
        const at: usize = @intCast(taken % ring_frames);
        const first: usize = @min(n, ring_frames - at);
        @memcpy(out[0..first], self.ring[at..][0..first]);
        @memcpy(out[first..n], self.ring[0 .. n - first]);
        @memset(out[n..count], .{ 0, 0 });
        self.taken.store(taken + n, .release);
        if (last) _ = self.after.fetchAdd(count - n, .acq_rel);
    }

    /// Runs on some thread of the device, also when it was asked to stop.
    fn stopped(self: *Speaker) callconv(.c) void {
        if (self.running.load(.acquire)) self.lost.store(true, .release);
    }

    fn start(self: *Speaker, silent: bool) Error!void {
        if (self.running.raw) return;
        const device = self.device orelse zatrix_device_open(@intFromBool(silent), fill, stopped, self) orelse return error.Failed;
        self.device = device;
        self.latency = zatrix_device_latency(device);
        self.setVolume(self.volume);
        self.running.store(true, .release);
        if (zatrix_device_start(device) == 0) return error.Failed;
    }

    /// Afterwards `fill` runs no more.
    fn stop(self: *Speaker) void {
        if (!self.running.raw) return;
        self.running.store(false, .release);
        if (zatrix_device_stop(self.device.?) == 0) self.lost.store(true, .release);
    }

    /// Only while stopped.
    fn reset(self: *Speaker) void {
        std.crypto.secureZero(Frame, &self.ring);
        self.pushed.raw = 0;
        self.taken.raw = 0;
        self.after.raw = 0;
        self.last.raw = false;
    }

    fn setVolume(self: *Speaker, volume: f32) void {
        self.volume = volume;
        if (self.device) |device| zatrix_device_volume(device, volume);
    }

    /// Frames that left the device too, as far as it says how many it holds.
    fn heard(self: *const Speaker) u64 {
        const taken = self.taken.load(.acquire);
        return @min(taken, taken + self.after.load(.acquire) -| self.latency);
    }

    fn isHeard(self: *const Speaker) bool {
        return self.running.raw and self.taken.load(.acquire) == self.pushed.raw and self.after.load(.acquire) >= self.latency;
    }

    fn close(self: *Speaker) void {
        self.running.store(false, .release);
        if (self.device) |device| zatrix_device_close(device);
        self.device = null;
        self.reset();
    }
};

const builtin = @import("builtin");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const tone = @embedFile("testdata/mono.ogg");

/// The real program as the helper, and no sound device.
fn testSound() Sound {
    return .{ .io = testing.io, .silent = true, .exe = @import("build_options").helper_exe };
}

const never: MediaBackend.Cancel = .init(false);

fn testOpen(sound: *Sound, bytes: Text) !*Clip {
    const opened = try open(sound, bytes, &never);
    return @ptrCast(@alignCast(opened.handle));
}

/// No helper runs any more, nor waits to be reaped.
fn expectNoHelper() !void {
    if (builtin.os.tag == .windows) return;
    try expectEqual(-1, std.c.waitpid(-1, null, std.c.W.NOHANG));
}

test "the helper decodes what this process would" {
    const wav = helper.testWav(20_000);
    for ([_]Text{ &wav, tone, @embedFile("testdata/stereo.ogg"), @embedFile("testdata/tone.flac"), @embedFile("testdata/tone.mp3") }) |bytes| {
        var sound = testSound();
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

test "what is no sound is unsupported" {
    var sound = testSound();
    try testing.expectError(error.Unsupported, testOpen(&sound, "GIF89a, not a sound at all"));
    try testing.expectError(error.Unsupported, testOpen(&sound, "OggS"));
    try expectNoHelper();
}

test "the helper has a sandbox and none of the open files" {
    if (builtin.os.tag != .linux) return;
    // Survives the start of another program, as files of careless libraries do.
    var pipe: [2]c_int = undefined;
    try expectEqual(0, std.c.pipe(&pipe));
    defer _ = std.c.close(pipe[0]);
    var sound = testSound();
    const clip = try testOpen(&sound, tone);
    defer close(null, clip);
    _ = std.c.close(pipe[1]);
    var byte: [1]u8 = undefined;
    try expectEqual(0, std.c.read(pipe[0], &byte, 1));

    var path: [64]u8 = undefined;
    var buffer: [8192]u8 = undefined;
    const status = try Io.Dir.cwd().readFile(testing.io, try std.fmt.bufPrint(&path, "/proc/{d}/status", .{clip.process.child.id.?}), &buffer);
    try expect(std.mem.find(u8, status, "NoNewPrivs:\t1\n") != null);
    try expect(std.mem.find(u8, status, "Seccomp:\t2\n") != null);
}

test "a bad helper costs the clip and little time" {
    if (builtin.os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const opened = "printf '\\1\\100\\0\\0\\0\\0\\0\\0\\0'\n";
    for ([_]struct { opens: bool, script: Text }{
        .{ .opens = false, .script = "exit 0" },
        .{ .opens = false, .script = "exec sleep 60" },
        .{ .opens = false, .script = "printf '\\1'; exec sleep 60" },
        .{ .opens = false, .script = "while :; do :; done" },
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
        var sound = testSound();
        sound.exe = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, file });
        sound.open_ms = if (case.opens) 5000 else 100;
        sound.answer_ms = 100;
        const begin = Io.Clock.awake.now(testing.io);
        if (case.opens) {
            const clip = try testOpen(&sound, "clip");
            defer close(null, clip);
            try testing.expectError(error.Failed, step(null, clip, false));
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
    var sound = testSound();
    sound.exe = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/helper", .{&tmp.sub_path});
    const clip = try testOpen(&sound, "clip");
    defer close(null, clip);
    try expectEqual(helper.Reply{ .kind = .sound, .value = 2 }, try clip.ask(.{ .kind = .read }));
    try testing.expectEqualSlices(Frame, &.{ .{ 0, 0 }, .{ 1, 0.5 } }, clip.chunk[0..2]);
}

test "what the speaker held is wiped" {
    var speaker: Speaker = .{};
    speaker.push(&.{ .{ 1, 1 }, .{ 0.5, 0.5 } });
    speaker.close();
    for (speaker.ring[0..2]) |frame| try expectEqual(Frame{ 0, 0 }, frame);
}

test "the speaker plays the ring in order and then silence" {
    var speaker: Speaker = .{ .latency = 4 };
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
    var rig: Rig = .{ .sound = testSound() };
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
    try expect(halted < 700);
    rig.player.seek(800);
    rig.player.setPlaying(true);
    const begin = Io.Clock.awake.now(testing.io);
    try rig.until(.ended, 1000);
    try expect(begin.untilNow(testing.io, .awake).toMilliseconds() >= 150);
    // Once more from the beginning.
    rig.player.setPlaying(true);
    try rig.until(.playing, 50);
    try expect(rig.update().position_ms < 700);
}

test "leaving a clip while it plays leaves nothing behind" {
    for ([_]enum { other_room, sign_out, shutdown }{ .other_room, .sign_out, .shutdown }) |how| {
        var rig: Rig = .{ .sound = testSound() };
        rig.start();
        defer rig.player.deinit();
        try rig.play(1, tone);
        try rig.until(.playing, 50);
        const begin = Io.Clock.awake.now(testing.io);
        switch (how) {
            .other_room => {
                try rig.play(2, @embedFile("testdata/stereo.ogg"));
                try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 50);
                try rig.until(.playing, 50);
                try expectEqual(500, rig.update().duration_ms);
            },
            .sign_out => {
                rig.player.stop();
                try expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 50);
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
        var rig: Rig = .{ .sound = testSound() };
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
        try expect(slowest < 50);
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
    var rig: Rig = .{ .sound = testSound() };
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
        // The number after the name, which may hold anything, and the state.
        var fields = std.mem.tokenizeScalar(u8, stat[(std.mem.findScalarLast(u8, stat, ')') orelse continue) + 1 ..], ' ');
        _ = fields.next();
        if (try std.fmt.parseInt(std.posix.pid_t, fields.next() orelse continue, 10) == pid) return child;
    }
    return error.NoChild;
}
