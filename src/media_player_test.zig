//! The player against a fake backend, with a clock that the tests move.
const std = @import("std");
const MediaPlayer = @import("MediaPlayer.zig");
const Fake = MediaPlayer.Fake;
const State = MediaPlayer.State;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const io = std.testing.io;

test {
    _ = @import("ui/MediaPlayer.zig");
}

const marker = "a decrypted voice message";

/// Counts bytes that were freed without having been wiped.
const WipeCheck = struct {
    freed: std.atomic.Value(usize) = .init(0),
    dirty: std.atomic.Value(usize) = .init(0),
    live: std.atomic.Value(usize) = .init(0),
    /// Makes the worker wait where it frees.
    hold: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),
    gave_up: std.atomic.Value(bool) = .init(false),
    ui_thread: std.Thread.Id = 0,

    fn allocator(self: *WipeCheck) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *WipeCheck = @ptrCast(@alignCast(ctx));
        _ = self.live.fetchAdd(len, .acq_rel);
        return std.testing.allocator.rawAlloc(len, alignment, ret);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *WipeCheck = @ptrCast(@alignCast(ctx));
        if (std.Thread.getCurrentId() != self.ui_thread) for (0..3000) |_| {
            if (!self.hold.load(.acquire)) break;
            self.held.store(true, .release);
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        } else self.gave_up.store(true, .release);
        for (memory) |byte| if (byte != 0) {
            _ = self.dirty.fetchAdd(1, .acq_rel);
        };
        _ = self.freed.fetchAdd(memory.len, .acq_rel);
        _ = self.live.fetchSub(memory.len, .acq_rel);
        std.testing.allocator.rawFree(memory, alignment, ret);
    }
};

const Rig = struct {
    fake: Fake = .{},
    wipes: WipeCheck = .{},
    player: MediaPlayer = .{ .io = io },
    now_ns: u64 = 0,
    visible: bool = true,
    active: bool = true,

    fn start(self: *Rig) void {
        self.player.backend = self.fake.backend();
        self.player.gpa = self.wipes.allocator();
        self.wipes.ui_thread = std.Thread.getCurrentId();
        self.open(1);
    }

    fn deinit(self: *Rig) void {
        self.player.deinit();
        std.testing.expectEqual(0, self.wipes.live.load(.acquire)) catch @panic("frames leaked");
    }

    fn open(self: *Rig, clip: u64) void {
        self.player.request(clip);
        self.deliver(clip);
    }

    fn deliver(self: *Rig, clip: u64) void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        const bytes = arena.allocator().dupe(u8, marker) catch @panic("out of memory");
        self.player.load(clip, arena, bytes);
    }

    fn tick(self: *Rig, ms: u64) void {
        self.now_ns += ms * std.time.ns_per_ms;
        self.player.update(self.now_ns, self.visible, self.active);
    }

    fn state(self: *Rig) State {
        return self.player.snapshot(self.player.clip orelse 0).state;
    }

    fn position(self: *Rig) u64 {
        return self.player.snapshot(self.player.clip orelse 0).position_ms;
    }

    /// Lets the worker work while the clock stands still.
    fn until(self: *Rig, context: anytype, done: fn (*Rig, @TypeOf(context)) bool) !void {
        for (0..10_000) |_| {
            self.tick(0);
            if (done(self, context)) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    fn untilState(self: *Rig, wanted: State) !void {
        try self.until(wanted, struct {
            fn done(rig: *Rig, value: State) bool {
                return rig.state() == value;
            }
        }.done);
    }

    /// Lets the time pass too.
    fn playUntil(self: *Rig, wanted: State) !void {
        for (0..2000) |_| {
            self.tick(20);
            if (self.state() == wanted) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    /// The worker sleeps and nobody woke it, so nothing happens until something changes.
    fn untilResting(self: *Rig) !void {
        try self.until({}, struct {
            fn done(rig: *Rig, _: void) bool {
                rig.player.mutex.lockUncancelable(io);
                defer rig.player.mutex.unlock(io);
                const waiting = rig.player.wake.state.load(.acquire);
                return waiting.waiters == 1 and waiting.signals == 0;
            }
        }.done);
    }

    fn untilFrame(self: *Rig) !void {
        try self.until({}, struct {
            fn done(rig: *Rig, _: void) bool {
                return rig.player.snapshot(rig.player.clip.?).frame != null and !rig.player.fresh;
            }
        }.done);
    }

    /// Nothing is left to do for the worker: every slot is taken.
    fn untilFull(self: *Rig) !void {
        try self.until({}, struct {
            fn done(rig: *Rig, _: void) bool {
                rig.player.mutex.lockUncancelable(io);
                defer rig.player.mutex.unlock(io);
                for (&rig.player.slots) |*slot| if (slot.state != .ready and slot.state != .shown) return false;
                return true;
            }
        }.done);
        // They may have filled only after the last look at them.
        self.tick(0);
    }

    fn untilFullOrEnd(self: *Rig) !void {
        try self.until({}, struct {
            fn done(rig: *Rig, _: void) bool {
                rig.player.mutex.lockUncancelable(io);
                defer rig.player.mutex.unlock(io);
                if (rig.player.shared_status.end_ms != null) return true;
                for (&rig.player.slots) |*slot| if (slot.state != .ready and slot.state != .shown) return false;
                return true;
            }
        }.done);
    }

    fn untilCount(self: *Rig, counter: *std.atomic.Value(u32), wanted: u32) !void {
        const Context = struct { counter: *std.atomic.Value(u32), wanted: u32 };
        try self.until(Context{ .counter = counter, .wanted = wanted }, struct {
            fn done(_: *Rig, context: Context) bool {
                return context.counter.load(.acquire) >= context.wanted;
            }
        }.done);
    }

    fn untilStalled(self: *Rig) !void {
        try self.until({}, struct {
            fn done(rig: *Rig, _: void) bool {
                return rig.fake.stalled.load(.acquire);
            }
        }.done);
    }
};

test "a clip loads, plays, pauses, ends and plays again" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try expectEqual(.loading, rig.state());
    try rig.untilState(.playing);
    try rig.untilFrame();
    rig.tick(100);
    try expectEqual(100, rig.position());
    rig.player.toggle();
    rig.tick(100);
    try expectEqual(.paused, rig.state());
    try expectEqual(100, rig.position());
    // A paused window draws nothing for a while.
    rig.now_ns += 200 * std.time.ns_per_ms;
    rig.player.toggle();
    rig.tick(0);
    try expectEqual(100, rig.position());
    for (0..200) |_| {
        if (rig.state() == .ended) break;
        rig.tick(20);
        try rig.untilFullOrEnd();
    }
    try expectEqual(.ended, rig.state());
    try expectEqual(1000, rig.position());
    rig.player.toggle();
    try expectEqual(.playing, rig.state());
    try expectEqual(0, rig.position());
}

test "a clip that is paused while it loads is ready with its first frame" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    rig.player.setPlaying(false);
    try rig.untilState(.ready);
    try rig.untilFrame();
    rig.tick(100);
    try expectEqual(0, rig.position());
    try expectEqual(.ready, rig.state());
    try expect(rig.player.snapshot(1).next_frame_s == null);
}

test "seeking moves the clip, also while paused, and stays inside it" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFrame();
    rig.player.setPlaying(false);
    rig.player.seek(500);
    try rig.untilFrame();
    try expectEqual(500, rig.position());
    try expectEqual(500, rig.player.slots[rig.player.shown.?].pts_ms);
    rig.player.seek(std.math.maxInt(u64));
    try expectEqual(1000, rig.position());
}

test "video shows the frame that is due and skips late ones" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.tick(90);
    // Of 0, 40 and 80 ms.
    try expectEqual(80, rig.player.slots[rig.player.shown.?].pts_ms);
    try rig.untilFull();
    const next = rig.player.snapshot(1).next_frame_s.?;
    try std.testing.expectApproxEqAbs(0.03, next, 0.0001);
}

test "video follows the sound, and the clock while muted" {
    var rig: Rig = .{ .fake = .{ .info = .{ .duration_ms = 1000, .has_audio = true, .has_video = true } } };
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.tick(200);
    try expectEqual(0, rig.position());
    rig.fake.audio_ms.store(80, .release);
    try rig.until({}, struct {
        fn done(r: *Rig, _: void) bool {
            return r.position() == 80;
        }
    }.done);
    try expectEqual(80, rig.player.slots[rig.player.shown.?].pts_ms);
    // A sound device that steps back does not take the clip with it.
    rig.fake.audio_ms.store(40, .release);
    try rig.until({}, struct {
        fn done(r: *Rig, _: void) bool {
            r.player.mutex.lockUncancelable(io);
            defer r.player.mutex.unlock(io);
            return r.player.shared_status.audio_ms == 40;
        }
    }.done);
    rig.tick(0);
    try expectEqual(80, rig.position());
    rig.player.setMuted(true);
    rig.tick(50);
    try expectEqual(130, rig.position());
    // The sound comes back where the picture is.
    rig.player.setMuted(false);
    try rig.untilCount(&rig.fake.seeks, 1);
    try expectEqual(130, rig.fake.sought_ms.load(.acquire));
}

test "a sound without a picture ends when it was heard" {
    var rig: Rig = .{ .fake = .{ .info = .{ .duration_ms = 1000, .has_audio = true } } };
    defer rig.deinit();
    rig.start();
    try rig.untilState(.playing);
    rig.player.setVolume(std.math.nan(f32));
    try expectEqual(0, rig.player.volume);
    rig.player.setVolume(0.5);
    try rig.until({}, struct {
        fn done(r: *Rig, _: void) bool {
            return r.fake.volume.load(.acquire) == 0.5 and r.fake.sounds.load(.acquire);
        }
    }.done);
    rig.fake.audio_ms.store(1000, .release);
    try rig.untilState(.ended);
}

test "starting a clip stops the one before, and its late bytes are dropped" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilState(.playing);
    rig.player.request(2);
    try expectEqual(.idle, rig.player.snapshot(1).state);
    try expectEqual(.loading, rig.player.snapshot(2).state);
    rig.player.request(3);
    rig.deliver(2);
    try expectEqual(.loading, rig.state());
    rig.deliver(3);
    try rig.untilState(.playing);
    try expectEqual(2, rig.fake.opens.load(.acquire));
    try expectEqual(1, rig.fake.closes.load(.acquire));
    rig.player.request(4);
    rig.player.loadFailed(3);
    try expectEqual(.loading, rig.state());
    rig.player.loadFailed(4);
    rig.tick(0);
    try expectEqual(.failed, rig.state());
}

test "signing out wipes the clip and every frame before their memory is freed" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.player.backend = rig.fake.backend();
    rig.player.gpa = rig.wipes.allocator();
    // The memory of the clip outlives it here, so that the test can look at it.
    var memory: [4096]u8 = @splat(0);
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    var arena: std.heap.ArenaAllocator = .init(fixed.allocator());
    const bytes = try arena.allocator().dupe(u8, marker);
    rig.player.request(1);
    rig.player.load(1, arena, bytes);
    try rig.untilFull();
    const drawn = rig.player.snapshot(1).frame.?.bgra;
    try expect(std.mem.allEqual(u8, drawn, 0xab));
    try expect(std.mem.find(u8, &memory, marker) != null);

    rig.player.shutdown();
    // The frame of the window that is being built may still draw it.
    try expect(std.mem.allEqual(u8, drawn, 0));
    try expect(std.mem.allEqual(u8, bytes, 0));
    try expect(std.mem.find(u8, &memory, marker) == null);
    rig.tick(0);
    try expectEqual(MediaPlayer.frame_slots * 4 * 2 * 4, rig.wipes.freed.load(.acquire));
    try expectEqual(0, rig.wipes.dirty.load(.acquire));
    try expectEqual(.idle, rig.player.snapshot(1).state);
    // It works again after signing in.
    rig.open(5);
    try rig.untilState(.playing);
}

test "leaving a room wipes the clip without waiting for the backend" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    const drawn = rig.player.snapshot(1).frame.?.bgra;
    rig.player.stop();
    try expect(std.mem.allEqual(u8, drawn, 0));
    try rig.until({}, struct {
        fn done(r: *Rig, _: void) bool {
            return r.wipes.live.load(.acquire) == 0;
        }
    }.done);
    try expectEqual(0, rig.wipes.dirty.load(.acquire));
    try expectEqual(1, rig.fake.closes.load(.acquire));
}

test "a frame that was overtaken is wiped while the clip is paused" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.fake.stall.store(.step, .release);
    rig.tick(90);
    rig.player.setPlaying(false);
    rig.fake.stall.store(.none, .release);
    rig.player.seek(500);
    try rig.untilFrame();
    try rig.until({}, struct {
        fn done(r: *Rig, _: void) bool {
            r.player.mutex.lockUncancelable(io);
            defer r.player.mutex.unlock(io);
            for (&r.player.slots) |*slot| switch (slot.state) {
                .shown => {},
                .free => if (!std.mem.allEqual(u8, slot.pixels, 0)) return false,
                else => return false,
            };
            return true;
        }
    }.done);
}

test "out of sight or in an inactive window nothing is decoded and the clock halts" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.tick(40);
    for ([_]*bool{ &rig.visible, &rig.active }) |shown| {
        shown.* = false;
        rig.tick(1);
        const at = rig.position();
        // While it plays, the worker also waits between two steps, which is no rest yet.
        try rig.until({}, struct {
            fn done(r: *Rig, _: void) bool {
                return !r.fake.sounds.load(.acquire);
            }
        }.done);
        try rig.untilResting();
        const steps = rig.fake.steps.load(.acquire);
        for (0..20) |_| rig.tick(100);
        try rig.untilResting();
        try expectEqual(steps, rig.fake.steps.load(.acquire));
        try expectEqual(at, rig.position());
        try expect(rig.player.snapshot(1).next_frame_s == null);
        try expect(!rig.fake.sounds.load(.acquire));
        shown.* = true;
        // The time away does not count.
        rig.tick(100);
        try expectEqual(at, rig.position());
        rig.tick(40);
        try expectEqual(at + 40, rig.position());
        try rig.untilFull();
    }
}

test "a clip in an inactive window stays silent when it opens" {
    var rig: Rig = .{ .active = false };
    defer rig.deinit();
    rig.tick(0);
    rig.player.setVolume(0.5);
    rig.start();
    try rig.untilState(.playing);
    try rig.untilResting();
    try expectEqual(0, rig.fake.steps.load(.acquire));
}

test "a clip that nobody can decode is unsupported, a damaged one failed" {
    var none: MediaPlayer = .{ .io = io };
    defer none.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const bytes = try arena.allocator().dupe(u8, marker);
    none.request(1);
    none.load(1, arena, bytes);
    try expectEqual(.unsupported, none.snapshot(1).state);
    try expect(none.thread == null);

    for ([_]MediaPlayer.MediaBackend.Error{ error.Unsupported, error.Failed, error.OutOfMemory }) |err| {
        var rig: Rig = .{ .fake = .{ .refuse = err } };
        defer rig.deinit();
        rig.start();
        try rig.untilState(if (err == error.Unsupported) .unsupported else .failed);
        rig.player.toggle();
        rig.player.seek(5);
        rig.tick(0);
        try expect(rig.player.snapshot(1).next_frame_s == null);
        // Another clip still plays.
        rig.fake.refuse = null;
        rig.open(2);
        try rig.untilState(.playing);
    }
}

test "clips and frames beyond the limits are refused" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    rig.player.request(2);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const huge = try arena.allocator().alloc(u8, MediaPlayer.max_bytes + 1);
    rig.player.load(2, arena, huge);
    try expectEqual(.failed, rig.state());
    rig.player.request(3);
    rig.player.load(3, .init(std.testing.allocator), "");
    try expectEqual(.failed, rig.state());

    for ([_]Fake{
        .{ .width = 0 },
        .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) },
        // More than its pixels.
        .{ .width = 100, .height = 100 },
    }) |fake| {
        var hostile: Rig = .{ .fake = fake };
        defer hostile.deinit();
        hostile.start();
        try hostile.untilState(.failed);
    }
}

test "a length that is wrong neither traps the clip nor shows" {
    for ([_]?u64{ 0, 1, std.math.maxInt(u64) }) |claimed| {
        var rig: Rig = .{ .fake = .{ .info = .{ .duration_ms = claimed, .has_video = true }, .length_ms = 80 } };
        defer rig.deinit();
        rig.start();
        try rig.untilFrame();
        try expectEqual(@as(?u64, if (claimed == 1) 1 else null), rig.player.snapshot(1).duration_ms);
        for (0..20) |_| {
            rig.tick(40);
            try rig.untilFullOrEnd();
        }
        try expectEqual(.ended, rig.state());
    }
}

test "a video whose sound is shorter shows its last frames and ends" {
    var rig: Rig = .{ .fake = .{ .info = .{ .duration_ms = 1000, .has_audio = true, .has_video = true }, .times = &.{ 0, 250, 500, 750 }, .sound_ms = 500 } };
    defer rig.deinit();
    rig.start();
    try rig.untilFrame();
    rig.fake.audio_ms.store(500, .release);
    try rig.playUntil(.ended);
    try expectEqual(1000, rig.position());
    try expectEqual(750, rig.player.slots[rig.player.shown.?].pts_ms);
}

test "a video without a frame, at all or after seeking, still ends" {
    var empty: Rig = .{ .fake = .{ .times = &.{} } };
    defer empty.deinit();
    empty.start();
    try empty.playUntil(.ended);
    try expect(empty.player.snapshot(1).next_frame_s == null);

    var rig: Rig = .{ .fake = .{ .times = &.{ 0, 480, 960 } } };
    defer rig.deinit();
    rig.start();
    try rig.untilFrame();
    rig.player.seek(990);
    try rig.playUntil(.ended);
    try expectEqual(1000, rig.position());
}

test "a clip goes on where it was after the window drew nothing" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.tick(10_000);
    try expectEqual(250, rig.position());
}

test "a sound that is unmuted before the first update is heard from its start" {
    var rig: Rig = .{ .fake = .{ .info = .{ .duration_ms = 1000, .has_audio = true } } };
    defer rig.deinit();
    rig.player.setMuted(true);
    rig.start();
    for (0..5000) |_| {
        rig.player.mutex.lockUncancelable(io);
        defer rig.player.mutex.unlock(io);
        if (rig.player.shared_status.end_ms != null) break;
        rig.player.mutex.unlock(io);
        defer rig.player.mutex.lockUncancelable(io);
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    rig.player.setMuted(false);
    rig.tick(0);
    try expect(rig.state() != .ended);
    try rig.untilCount(&rig.fake.seeks, 1);
    try expectEqual(0, rig.fake.sought_ms.load(.acquire));
    try rig.untilState(.playing);
}

test "the window does not wait while the worker frees frames" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.wipes.hold.store(true, .release);
    rig.player.stop();
    for (0..5000) |_| {
        if (rig.wipes.held.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    rig.tick(0);
    rig.wipes.hold.store(false, .release);
    try expect(!rig.wipes.gave_up.load(.acquire));
}

test "a frame that comes too late is left out" {
    var rig: Rig = .{ .fake = .{ .times = &.{ 0, 80, 40, 120 } } };
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.tick(125);
    try expectEqual(.playing, rig.state());
    try expectEqual(120, rig.player.slots[rig.player.shown.?].pts_ms);
}

test "commands and frames do not pile up while the backend hangs" {
    var rig: Rig = .{};
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    try expectEqual(MediaPlayer.frame_slots, rig.fake.frames.load(.acquire));
    try expectEqual(MediaPlayer.frame_slots * 4 * 2 * 4, rig.wipes.live.load(.acquire));
    rig.fake.stall.store(.step, .release);
    rig.tick(90);
    try rig.untilStalled();
    // None of these wait for the call that hangs, or the test would hang too.
    for (0..1000) |ms| {
        rig.player.seek(ms);
        rig.player.toggle();
        rig.player.setVolume(0.2);
        rig.player.setMuted(ms % 2 == 0);
        rig.tick(1);
    }
    try expect(rig.fake.stalled.load(.acquire));
    try expectEqual(0, rig.fake.seeks.load(.acquire));
    rig.fake.stall.store(.none, .release);
    try rig.untilCount(&rig.fake.seeks, 1);
    try rig.untilFrame();
    try expectEqual(1, rig.fake.seeks.load(.acquire));
    try expectEqual(999, rig.fake.sought_ms.load(.acquire));
}

test "a call that hangs is canceled by another clip and by shutting down" {
    for ([_]Fake.Stall{ .open, .step }) |call| {
        var rig: Rig = .{};
        defer rig.deinit();
        rig.fake.stall.store(call, .release);
        rig.start();
        try rig.untilStalled();
        rig.open(2);
        try expectEqual(.loading, rig.state());
        try rig.untilCount(&rig.fake.opens, 2);
        try expectEqual(1, rig.fake.closes.load(.acquire));
        try rig.untilStalled();
        rig.player.shutdown();
        try expectEqual(2, rig.fake.closes.load(.acquire));
        try expectEqual(.idle, rig.state());
    }
}

test "the backend knows the clock when it makes a frame, so that it can leave out late ones" {
    var rig: Rig = .{};
    rig.start();
    defer rig.deinit();
    try rig.untilState(.playing);
    try rig.until(@as(u64, 0), struct {
        fn done(r: *Rig, _: u64) bool {
            r.tick(5);
            const clock = r.fake.clock_ms.load(.acquire);
            return clock > 300 and clock <= r.position();
        }
    }.done);
    rig.player.seek(100);
    try rig.until(@as(u64, 100), struct {
        fn done(r: *Rig, ms: u64) bool {
            return r.fake.clock_ms.load(.acquire) == ms;
        }
    }.done);
}

test "out of sight a video with sound is heard to its end without making a frame" {
    var rig: Rig = .{ .fake = .{ .info = .{ .duration_ms = 1000, .has_audio = true, .has_video = true }, .sound_ms = 600 } };
    defer rig.deinit();
    rig.start();
    try rig.untilFull();
    rig.visible = false;
    rig.tick(1);
    // One may have been on its way.
    try rig.untilFull();
    const frames = rig.fake.frames.load(.acquire);
    const Heard = struct {
        fn done(r: *Rig, ms: u64) bool {
            r.fake.audio_ms.store(ms, .release);
            r.tick(5);
            return r.position() == ms;
        }
    };
    try rig.until(@as(u64, 500), Heard.done);
    try expect(rig.fake.sounds.load(.acquire));
    try expectEqual(frames, rig.fake.frames.load(.acquire));
    rig.visible = true;
    try rig.untilCount(&rig.fake.frames, frames + 1);
    try rig.untilFull();
    rig.visible = false;
    rig.tick(1);
    // The sound device runs on in silence.
    try rig.until(@as(u64, 1000), Heard.done);
    try rig.playUntil(.ended);
    try rig.until({}, struct {
        fn done(r: *Rig, _: void) bool {
            return !r.fake.sounds.load(.acquire);
        }
    }.done);
}

test "a frame has the size that the view asks for, and a paused one is made again when that grows" {
    var rig: Rig = .{ .fake = .{ .info = .{ .duration_ms = 1000, .has_audio = true, .has_video = true } } };
    defer rig.deinit();
    rig.tick(0);
    rig.player.setFrameSize(400, 300);
    rig.start();
    try rig.untilFull();
    try expectEqual(400 << 16 | 300, rig.fake.box.load(.acquire));
    rig.player.setPlaying(false);
    try rig.untilState(.paused);
    // Smaller is sharp enough.
    rig.player.setFrameSize(200, 150);
    try rig.untilResting();
    try expectEqual(0, rig.fake.seeks.load(.acquire));
    rig.player.setFrameSize(1600, 900);
    try rig.untilCount(&rig.fake.seeks, 1);
    try rig.untilCount(&rig.fake.frames, 4);
    try rig.untilResting();
    try expectEqual(1600 << 16 | 900, rig.fake.box.load(.acquire));
    try expectEqual(1, rig.fake.opens.load(.acquire));
    try expectEqual(.paused, rig.state());
}
