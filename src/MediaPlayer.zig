//! Plays one audio or video clip at a time, from memory.
//!
//! The UI thread owns the player and calls everything here. One worker thread does all calls of the
//! backend. A lock guards what they share and is never held during a backend call, so no call but
//! `shutdown` and `deinit` waits for the backend. The clip and its frames never reach the disk and
//! are wiped when they are no longer needed.
const std = @import("std");
const session_mod = @import("session.zig");
const Media = @import("Inbox.zig").Media;
const MediaPlayer = @This();
const Text = []const u8;

pub const max_bytes: usize = Media.max_fetch_bytes;
/// Decoded frames in memory, with the one on the screen.
pub const frame_slots = 3;
/// A backend scales larger pictures down.
pub const max_frame_pixels: usize = 1920 * 1080;
/// A longer clip has no known length, and none of its frames may be later.
pub const max_duration_ms: u64 = 24 * 60 * 60 * 1000;
/// A window that draws nothing holds the clock of a silent clip.
const max_tick_ns: u64 = 250 * std.time.ns_per_ms;

/// Demuxes, decodes, resamples and plays sound. Only the worker calls it, and any call may block.
pub const MediaBackend = struct {
    pub const Error = error{ Unsupported, Failed, Canceled, OutOfMemory };
    pub const Cancel = std.atomic.Value(bool);

    pub const Info = struct { duration_ms: ?u64 = null, has_audio: bool = false, has_video: bool = false };
    pub const Clip = struct { handle: *anyopaque, info: Info };
    pub const Output = struct { playing: bool = false, volume: f32 = 1, muted: bool = false };
    /// What the next frame is for.
    pub const Wanted = struct {
        /// Where the clip is. A frame may be left out if a later one is due by then.
        clock_ms: u64 = 0,
        /// The most that is of use. A frame keeps its proportions.
        width: u16 = max_side,
        height: u16 = max_side,

        const max_side = 1920;
    };
    pub const Frame = struct {
        pts_ms: u64,
        width: u32,
        height: u32,
        /// Opaque BGRA without padding, valid until the next call.
        bgra: Text,
    };
    pub const Step = union(enum) {
        frame: Frame,
        /// Progress without a frame.
        more,
        /// The sound device has enough for now.
        idle,
        /// Nothing is left to decode, or to hear unless muted. The value is where the clip ends.
        end: u64,
    };

    pub const VTable = struct {
        /// `bytes` and `cancel` stay valid until `close`. Every call returns soon once `cancel` is set.
        open: *const fn (ctx: ?*anyopaque, bytes: Text, cancel: *const Cancel) Error!Clip,
        /// Decodes a little and feeds the sound device. Returns a frame only if `want` says for what. Frames
        /// come in the order they are shown, not the one they are stored in. One that is earlier than
        /// the last is left out.
        step: *const fn (ctx: ?*anyopaque, handle: *anyopaque, want: ?Wanted) Error!Step,
        seek: *const fn (ctx: ?*anyopaque, handle: *anyopaque, ms: u64) Error!void,
        output: *const fn (ctx: ?*anyopaque, handle: *anyopaque, output: Output) void,
        /// What the sound device has played, on the time line of the clip. Runs on in silence where the
        /// sound is shorter than the picture, which follows it. After `end` it may stand still.
        position: *const fn (ctx: ?*anyopaque, handle: *anyopaque) u64,
        /// Wipes and frees what it decoded.
        close: *const fn (ctx: ?*anyopaque, handle: *anyopaque) void,
    };

    ctx: ?*anyopaque = null,
    /// Null plays nothing. `Sound.backend` plays sound.
    vtable: ?*const VTable = null,

    pub const unsupported: MediaBackend = .{};

    pub fn isAlwaysUnsupported(self: MediaBackend) bool {
        return self.vtable == null;
    }
};

pub const State = enum { idle, loading, ready, playing, paused, ended, unsupported, failed };

pub const Shown = struct { width: u32, height: u32, bgra: Text };

/// What a view needs to draw a clip.
pub const Snapshot = struct {
    state: State = .idle,
    position_ms: u64 = 0,
    duration_ms: ?u64 = null,
    volume: f32 = 1,
    muted: bool = false,
    /// Valid until the next `update`. Wiped before that if the clip stops.
    frame: ?Shown = null,
    /// Seconds until there is something new to draw.
    next_frame_s: ?f32 = null,
};

const Job = struct {
    generation: u64,
    arena: std.heap.ArenaAllocator,
    bytes: Text,
    backend: MediaBackend = .unsupported,

    fn wipe(self: Job) void {
        std.crypto.secureZero(u8, @constCast(self.bytes));
        self.arena.deinit();
    }
};

/// What the user wants. The latest value wins, so no number of commands makes it grow.
const Want = struct {
    output: MediaBackend.Output = .{},
    /// False while nobody can see the clip.
    decode: bool = true,
    /// Changes all the time, and wakes nobody.
    frame: MediaBackend.Wanted = .{},
    seek_serial: u64 = 0,
    seek_ms: u64 = 0,

    /// Out of sight a clip is still heard. One without sound halts.
    fn heard(self: Want, info: MediaBackend.Info) MediaBackend.Output {
        var output_now = self.output;
        output_now.playing = output_now.playing and (self.decode or info.has_audio);
        return output_now;
    }
};

const Status = struct {
    phase: enum { opening, open, unsupported, failed } = .opening,
    info: MediaBackend.Info = .{},
    /// The last seek that the frames and the times below belong to.
    seek_serial: u64 = 0,
    audio_ms: u64 = 0,
    end_ms: ?u64 = null,
};

const Slot = struct {
    /// The worker owns the pixels of `free`, `busy` and `stale` ones, the UI thread the others.
    state: enum { free, busy, ready, shown, stale, retired } = .free,
    pixels: []u8 = &.{},
    pts_ms: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
};

io: std.Io,
/// What `load` plays with.
backend: MediaBackend = .unsupported,
/// For decoded frames. Used by both threads.
gpa: std.mem.Allocator = session_mod.zeroing_gpa,

// Of the UI thread.
thread: ?std.Thread = null,
clip: ?u64 = null,
/// The bytes of the clip are not here yet.
waiting: bool = false,
status: Status = .{},
playing: bool = false,
started: bool = false,
ended: bool = false,
suspended: bool = false,
volume: f32 = 1,
muted: bool = false,
position_ns: u64 = 0,
last_ns: u64 = 0,
/// The clip ran at the last `update`, so the time since then counts.
ticking: bool = false,
shown: ?usize = null,
/// Shows the next frame whatever its time, after opening and seeking.
fresh: bool = true,
next_frame_s: ?f32 = null,

// Shared, guarded by `mutex`.
mutex: std.Io.Mutex = .init,
wake: std.Io.Condition = .init,
/// Changes with every clip, so late work for an old one is dropped.
generation: u64 = 0,
pending: ?Job = null,
want: Want = .{},
shared_status: Status = .{},
slots: [frame_slots]Slot = @splat(.{}),
quit: bool = false,
cancel: MediaBackend.Cancel = .init(false),

pub fn deinit(self: *MediaPlayer) void {
    self.shutdown();
    self.releaseRetired();
}

/// Makes `clip` the active one and stops the one before. It loads until `load` or `loadFailed`, then
/// plays.
pub fn request(self: *MediaPlayer, clip: u64) void {
    self.stop();
    self.clip = clip;
    self.waiting = true;
    self.playing = true;
}

/// Takes the arena that holds `bytes`, whatever happens. It must be on `session.zeroing_gpa`, as that
/// of an `Action` is, because its last part is freed on the worker. Bytes of a clip that is no longer wanted are
/// wiped. The player must not move from now on until `shutdown`.
pub fn load(self: *MediaPlayer, clip: u64, arena: std.heap.ArenaAllocator, bytes: Text) void {
    self.loadWith(self.backend, clip, arena, bytes);
}

pub fn loadWith(self: *MediaPlayer, backend: MediaBackend, clip: u64, arena: std.heap.ArenaAllocator, bytes: Text) void {
    var job: Job = .{ .generation = 0, .arena = arena, .bytes = bytes, .backend = backend };
    if (!self.isWaitingFor(clip)) return job.wipe();
    self.waiting = false;
    if (bytes.len == 0 or bytes.len > max_bytes) return self.refuse(job, .failed);
    if (backend.isAlwaysUnsupported()) return self.refuse(job, .unsupported);
    if (self.thread == null) self.thread = std.Thread.spawn(.{}, run, .{self}) catch return self.refuse(job, .failed);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    job.generation = self.generation;
    self.status = .{};
    self.shared_status = .{};
    self.want = .{ .output = self.output(), .decode = !self.suspended, .frame = .{ .width = self.want.frame.width, .height = self.want.frame.height } };
    self.pending = job;
    self.wake.signal(self.io);
}

pub fn loadFailed(self: *MediaPlayer, clip: u64) void {
    if (!self.isWaitingFor(clip)) return;
    self.waiting = false;
    self.status = .{ .phase = .failed };
}

fn isWaitingFor(self: *const MediaPlayer, clip: u64) bool {
    return self.waiting and self.clip == clip;
}

fn refuse(self: *MediaPlayer, job: Job, phase: @FieldType(Status, "phase")) void {
    job.wipe();
    self.status = .{ .phase = phase };
}

/// Forgets the clip, for instance when the room changes. The worker wipes what it still uses as soon
/// as the backend lets go of it.
pub fn stop(self: *MediaPlayer) void {
    if (self.clip == null) return;
    if (self.shown) |index| std.crypto.secureZero(u8, self.slots[index].pixels);
    var dropped: ?Job = null;
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.generation += 1;
        self.cancel.store(true, .release);
        dropped = self.pending;
        self.pending = null;
        // The frame being built may still point here, so the memory stays until `update`.
        if (self.shown) |index| self.slots[index].state = .retired;
        self.wake.signal(self.io);
    }
    if (dropped) |job| job.wipe();
    self.shown = null;
    self.clip = null;
    self.waiting = false;
    self.playing = false;
    self.started = false;
    self.ended = false;
    self.fresh = true;
    self.position_ns = 0;
    self.ticking = false;
    self.next_frame_s = null;
    self.status = .{};
}

/// Stops the worker and waits for it. Afterwards nothing of any clip is left in memory, unless the sound
/// server hangs: a thread of `Sound` then keeps up to 680 ms of sound until the server answers or goes
/// away. Call it before the session or the window goes away. The player can be used again.
pub fn shutdown(self: *MediaPlayer) void {
    self.stop();
    const thread = self.thread orelse return;
    self.mutex.lockUncancelable(self.io);
    self.quit = true;
    self.cancel.store(true, .release);
    self.wake.signal(self.io);
    self.mutex.unlock(self.io);
    thread.join();
    self.thread = null;
    self.quit = false;
}

pub fn toggle(self: *MediaPlayer) void {
    self.setPlaying(!self.playing);
}

pub fn setPlaying(self: *MediaPlayer, playing: bool) void {
    if (self.clip == null) return;
    if (playing and self.ended) self.seek(0);
    self.playing = playing;
    self.send();
}

/// A clip that had ended waits there, paused.
pub fn seek(self: *MediaPlayer, ms: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.seekLocked(ms);
}

fn seekLocked(self: *MediaPlayer, ms: u64) void {
    if (self.waiting or self.clip == null or self.status.phase != .open) return;
    const target: u64 = @min(ms, self.status.info.duration_ms orelse max_duration_ms);
    self.position_ns = target * std.time.ns_per_ms;
    self.ended = false;
    self.fresh = true;
    self.want.seek_serial += 1;
    self.want.seek_ms = target;
    self.want.frame.clock_ms = target;
    self.wake.signal(self.io);
}

pub fn setVolume(self: *MediaPlayer, volume: f32) void {
    self.volume = if (volume >= 0) @min(volume, 1) else 0;
    self.send();
}

pub fn setMuted(self: *MediaPlayer, muted: bool) void {
    if (self.muted == muted) return;
    self.muted = muted;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (!muted and self.clip != null and !self.waiting) {
        // The worker may have opened the clip, and begun it muted, since the last `update`.
        if (self.status.phase == .opening) self.status = self.shared_status;
        // Muted, the clip did not follow the sound, which has to come back to where it is.
        if (self.status.info.has_audio and !self.ended) self.seekLocked(self.position_ns / std.time.ns_per_ms);
    }
    self.sendLocked();
}

fn output(self: *const MediaPlayer) MediaBackend.Output {
    return .{ .playing = self.playing, .volume = self.volume, .muted = self.muted };
}

fn send(self: *MediaPlayer) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.sendLocked();
}

fn sendLocked(self: *MediaPlayer) void {
    const now = self.output();
    if (std.meta.eql(now, self.want.output) and self.want.decode == !self.suspended) return;
    self.want.output = now;
    self.want.decode = !self.suspended;
    self.wake.signal(self.io);
}

/// The most pixels that the view has for a frame. A paused clip makes its frame again if it can be sharper.
pub fn setFrameSize(self: *MediaPlayer, width: u16, height: u16) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const wanted = &self.want.frame;
    const grows = width > wanted.width or height > wanted.height;
    wanted.width = @max(1, width);
    wanted.height = @max(1, height);
    if (grows and !self.playing and !self.ended and self.status.info.has_video) self.seekLocked(self.position_ns / std.time.ns_per_ms);
}

/// Moves the clock and picks the frame to show. Call it once at the start of every window frame, with
/// a clock that never goes back. A clip that is out of sight or in an inactive window makes no frames.
/// It is still heard, and halts if it has no sound.
pub fn update(self: *MediaPlayer, now_ns: u64, visible: bool, window_active: bool) void {
    self.releaseRetired();
    const tick = if (self.ticking) @min(now_ns -| self.last_ns, max_tick_ns) else 0;
    self.last_ns = now_ns;
    self.ticking = false;
    self.suspended = !visible or !window_active;
    if (self.clip == null) return;
    self.next_frame_s = null;
    if (self.waiting) return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.sendLocked();
    if (self.status.phase == .unsupported or self.status.phase == .failed) return;
    self.status = self.shared_status;
    self.next_frame_s = 0.05;
    if (self.status.phase != .open) return;
    // Times and frames from before the last seek mean nothing.
    if (self.status.seek_serial != self.want.seek_serial) return;
    const info = self.status.info;
    const audible = info.has_audio and !self.muted;
    const end_ms = self.status.end_ms;
    self.ticking = self.playing and (!self.suspended or info.has_audio);
    if (self.ticking) {
        self.started = true;
        if (audible) self.position_ns = @max(self.position_ns, self.status.audio_ms * std.time.ns_per_ms);
        // The sound leads until its end, and a silent video waits for its first frame.
        if (end_ms != null or !audible and !(info.has_video and self.fresh)) self.position_ns += tick;
        self.position_ns = @min(self.position_ns, max_duration_ms * std.time.ns_per_ms);
    }
    const position = self.position_ns / std.time.ns_per_ms;
    self.want.frame.clock_ms = position;
    const next = self.pickFrame(position);
    if (self.ticking and next == null) if (end_ms) |end| if (position >= end or audible and !info.has_video) {
        self.ended = true;
        self.playing = false;
        self.ticking = false;
        self.position_ns = end * std.time.ns_per_ms;
        self.sendLocked();
    };
    self.next_frame_s = if (self.ticking)
        if (self.suspended) 0.1 else if (next orelse end_ms) |due| std.math.clamp(@as(f32, @floatFromInt(due -| position)) / 1000, 0.001, 0.1) else if (info.has_video) 0.01 else 0.1
    else if (info.has_video and self.fresh and end_ms == null and !self.suspended) 0.05 else null;
}

/// Shows the latest frame that is due and drops those it overtakes. Returns the time of the next one.
fn pickFrame(self: *MediaPlayer, position_ms: u64) ?u64 {
    while (true) {
        var first: ?usize = null;
        for (&self.slots, 0..) |*slot, index| {
            if (slot.state == .ready and (first == null or slot.pts_ms < self.slots[first.?].pts_ms)) first = index;
        }
        const index = first orelse return null;
        if (!self.fresh and self.slots[index].pts_ms > position_ms) return self.slots[index].pts_ms;
        self.fresh = false;
        if (self.shown) |old| self.slots[old].state = .stale;
        self.slots[index].state = .shown;
        self.shown = index;
        self.wake.signal(self.io);
    }
}

pub fn snapshot(self: *const MediaPlayer, clip: u64) Snapshot {
    if (self.clip != clip) return .{ .volume = self.volume, .muted = self.muted };
    return .{
        .state = if (self.waiting) .loading else switch (self.status.phase) {
            .opening => .loading,
            .unsupported => .unsupported,
            .failed => .failed,
            .open => if (self.ended) .ended else if (self.playing) .playing else if (self.started) .paused else .ready,
        },
        // The length that a file claims can be too short.
        .position_ms = @min(self.position_ns / std.time.ns_per_ms, self.status.info.duration_ms orelse max_duration_ms),
        .duration_ms = self.status.info.duration_ms,
        .volume = self.volume,
        .muted = self.muted,
        .frame = if (self.shown) |index| .{ .width = self.slots[index].width, .height = self.slots[index].height, .bgra = self.slots[index].pixels } else null,
        .next_frame_s = self.next_frame_s,
    };
}

/// Of wiped pixels. `free` would write over them first, and a test could not see that they were.
fn freePixels(self: *MediaPlayer, pixels: []u8) void {
    if (pixels.len > 0) self.gpa.rawFree(pixels, .of(u8), @returnAddress());
}

fn releaseRetired(self: *MediaPlayer) void {
    var retired: [frame_slots][]u8 = @splat(&.{});
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.slots, &retired) |*slot, *pixels| if (slot.state == .retired) {
            pixels.* = slot.pixels;
            slot.* = .{};
            self.wake.signal(self.io);
        };
    }
    for (retired) |pixels| self.freePixels(pixels);
}

// The rest runs on the worker.

fn run(self: *MediaPlayer) void {
    while (self.take()) |job| {
        self.play(job) catch |err| self.fail(job.generation, err);
        self.freeSlots();
        job.wipe();
    }
}

fn take(self: *MediaPlayer) ?Job {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    while (!self.quit) {
        if (self.pending) |job| {
            self.pending = null;
            self.cancel.store(false, .release);
            return job;
        }
        self.wake.waitUncancelable(self.io, &self.mutex);
    }
    return null;
}

fn fail(self: *MediaPlayer, generation: u64, err: MediaBackend.Error) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.generation == generation) self.shared_status.phase = if (err == error.Unsupported) .unsupported else .failed;
}

/// Returns when the clip is no longer wanted.
fn play(self: *MediaPlayer, job: Job) MediaBackend.Error!void {
    const backend = job.backend.vtable.?;
    const ctx = job.backend.ctx;
    const clip = try backend.open(ctx, job.bytes, &self.cancel);
    defer backend.close(ctx, clip.handle);
    var info = clip.info;
    if (!info.has_audio and !info.has_video) return error.Unsupported;
    if (info.duration_ms) |ms| if (ms == 0 or ms > max_duration_ms) {
        info.duration_ms = null;
    };

    var serial: ?u64 = null;
    var set: MediaBackend.Output = .{};
    // A paused video still shows where it is.
    var primed = false;
    var end_ms: ?u64 = null;
    var last_pts: u64 = 0;
    while (true) {
        self.wipeStale();
        var room = false;
        const want, const heard = wait: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (true) {
                if (self.generation != job.generation or self.quit) return;
                if (serial == null) {
                    serial = self.want.seek_serial;
                    self.shared_status = .{ .phase = .open, .info = info, .seek_serial = serial.? };
                }
                room = false;
                var stale = false;
                for (&self.slots) |*slot| switch (slot.state) {
                    .free => room = info.has_video and self.want.decode,
                    .stale => stale = true,
                    else => {},
                };
                const now = self.want.heard(info);
                const decode = end_ms == null and if (now.playing) room or info.has_audio else room and !primed;
                if (decode or stale or self.want.seek_serial != serial.? or !std.meta.eql(now, set)) break :wait .{ self.want, now };
                self.wake.waitUncancelable(self.io, &self.mutex);
            }
        };
        if (want.seek_serial != serial.?) {
            try backend.seek(ctx, clip.handle, want.seek_ms);
            serial = want.seek_serial;
            primed = false;
            end_ms = null;
            last_pts = 0;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.generation != job.generation) return;
            for (&self.slots) |*slot| if (slot.state == .ready) {
                slot.state = .stale;
            };
            self.shared_status.seek_serial = want.seek_serial;
            self.shared_status.audio_ms = want.seek_ms;
            self.shared_status.end_ms = null;
            continue;
        }
        if (!std.meta.eql(heard, set)) {
            backend.output(ctx, clip.handle, heard);
            set = heard;
        }
        if (end_ms != null or !(heard.playing or (room and !primed))) continue;
        const step = try backend.step(ctx, clip.handle, if (room) want.frame else null);
        switch (step) {
            .frame => |frame| {
                if (!room or frame.pts_ms > max_duration_ms) return error.Failed;
                if (frame.pts_ms >= last_pts) {
                    last_pts = frame.pts_ms;
                    primed = true;
                    try self.keep(frame);
                }
            },
            .more, .idle => {},
            .end => |ms| end_ms = @min(ms, max_duration_ms),
        }
        // Only frames that nobody asks for are left.
        if (step == .idle and info.has_video and !want.decode) if (info.duration_ms) |ms| if (want.frame.clock_ms >= ms) {
            end_ms = ms;
        };
        const audio_ms = if (info.has_audio) @min(backend.position(ctx, clip.handle), max_duration_ms) else 0;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.generation != job.generation) return;
        self.shared_status.audio_ms = audio_ms;
        self.shared_status.end_ms = end_ms;
        if (step == .idle) self.wake.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
    }
}

/// Copies a frame into a free slot.
fn keep(self: *MediaPlayer, frame: MediaBackend.Frame) MediaBackend.Error!void {
    const pixels = @as(u64, frame.width) * frame.height;
    if (pixels == 0 or pixels > max_frame_pixels or frame.bgra.len != pixels * 4) return error.Failed;
    const slot = self.claim(&.{.free}) orelse return error.Failed;
    var state: @FieldType(Slot, "state") = .free;
    defer self.release(slot, state);
    if (slot.pixels.len != frame.bgra.len) {
        self.freePixels(slot.pixels);
        slot.pixels = &.{};
        slot.pixels = try self.gpa.alloc(u8, frame.bgra.len);
    }
    @memcpy(slot.pixels, frame.bgra);
    slot.pts_ms = frame.pts_ms;
    slot.width = frame.width;
    slot.height = frame.height;
    state = .ready;
}

/// Takes a slot from the others, so that its pixels can change without the lock.
fn claim(self: *MediaPlayer, states: []const @FieldType(Slot, "state")) ?*Slot {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (&self.slots) |*slot| if (std.mem.findScalar(@FieldType(Slot, "state"), states, slot.state) != null) {
        slot.state = .busy;
        return slot;
    };
    return null;
}

fn release(self: *MediaPlayer, slot: *Slot, state: @FieldType(Slot, "state")) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    slot.state = state;
}

/// Wipes the frames that nobody shows any more.
fn wipeStale(self: *MediaPlayer) void {
    while (self.claim(&.{.stale})) |slot| {
        std.crypto.secureZero(u8, slot.pixels);
        self.release(slot, .free);
    }
}

/// Wipes all frames but the one on the screen, and gives their memory back.
fn freeSlots(self: *MediaPlayer) void {
    var taken: [frame_slots]*Slot = undefined;
    var count: usize = 0;
    while (self.claim(&.{ .free, .ready, .stale })) |slot| : (count += 1) {
        std.crypto.secureZero(u8, slot.pixels);
        self.freePixels(slot.pixels);
        slot.pixels = &.{};
        taken[count] = slot;
    }
    for (taken[0..count]) |slot| self.release(slot, .free);
}

/// Plays clips that a test describes, without a decoder or a sound device.
pub const Fake = struct {
    info: MediaBackend.Info = .{ .duration_ms = 1000, .has_video = true },
    /// Where the clip ends, whatever `info` claims.
    length_ms: u64 = 1000,
    interval_ms: u64 = 40,
    /// The times of the frames, in the order they come. Null has one every `interval_ms`.
    times: ?[]const u64 = null,
    /// Where the sound ends, if before the clip.
    sound_ms: ?u64 = null,
    width: u32 = 4,
    height: u32 = 2,
    refuse: ?MediaBackend.Error = null,
    /// Every byte of every frame.
    pixel: u8 = 0xab,

    /// The call that hangs until it is canceled or this changes.
    stall: std.atomic.Value(Stall) = .init(.none),
    stalled: std.atomic.Value(bool) = .init(false),
    /// What the sound device has played.
    audio_ms: std.atomic.Value(u64) = .init(0),
    opens: std.atomic.Value(u32) = .init(0),
    closes: std.atomic.Value(u32) = .init(0),
    frames: std.atomic.Value(u32) = .init(0),
    steps: std.atomic.Value(u32) = .init(0),
    seeks: std.atomic.Value(u32) = .init(0),
    sought_ms: std.atomic.Value(u64) = .init(0),
    /// The clock that came with the last request for a frame.
    clock_ms: std.atomic.Value(u64) = .init(0),
    /// Its width and height, 16 bits each.
    box: std.atomic.Value(u32) = .init(0),
    volume: std.atomic.Value(f32) = .init(0),
    sounds: std.atomic.Value(bool) = .init(false),

    next_ms: u64 = 0,
    next_index: usize = 0,
    muted: bool = false,
    canceled: *const MediaBackend.Cancel = undefined,
    picture: [64]u8 = undefined,

    pub const Stall = enum(u8) { none, open, step };

    pub fn backend(self: *Fake) MediaBackend {
        return .{ .ctx = self, .vtable = &.{ .open = open, .step = step, .seek = seekTo, .output = setOutput, .position = position, .close = close } };
    }

    fn of(ctx: ?*anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn hang(self: *Fake, call: Stall) MediaBackend.Error!void {
        while (self.stall.load(.acquire) == call) {
            self.stalled.store(true, .release);
            if (self.canceled.load(.acquire)) return error.Canceled;
            std.Thread.yield() catch {};
        }
        self.stalled.store(false, .release);
    }

    fn open(ctx: ?*anyopaque, _: Text, canceled: *const MediaBackend.Cancel) MediaBackend.Error!MediaBackend.Clip {
        const self = of(ctx);
        _ = self.opens.fetchAdd(1, .acq_rel);
        self.canceled = canceled;
        self.next_ms = 0;
        self.next_index = 0;
        self.muted = false;
        self.audio_ms.store(0, .release);
        errdefer _ = self.closes.fetchAdd(1, .acq_rel);
        try self.hang(.open);
        if (self.refuse) |err| return err;
        return .{ .handle = self, .info = self.info };
    }

    fn step(ctx: ?*anyopaque, _: *anyopaque, want: ?MediaBackend.Wanted) MediaBackend.Error!MediaBackend.Step {
        const self = of(ctx);
        _ = self.steps.fetchAdd(1, .acq_rel);
        try self.hang(.step);
        const next = if (self.info.has_video) self.nextTime() else null;
        if (want) |wanted| {
            self.clock_ms.store(wanted.clock_ms, .release);
            self.box.store(@as(u32, wanted.width) << 16 | wanted.height, .release);
        }
        if (want != null) if (next) |pts_ms| {
            const pixels = self.picture[0..@min(self.picture.len, @as(u64, self.width) * self.height *| 4)];
            @memset(pixels, self.pixel);
            self.next_ms += self.interval_ms;
            self.next_index += 1;
            _ = self.frames.fetchAdd(1, .acq_rel);
            return .{ .frame = .{ .pts_ms = pts_ms, .width = self.width, .height = self.height, .bgra = pixels } };
        };
        const heard = !self.info.has_audio or self.muted or self.audio_ms.load(.acquire) >= self.sound_ms orelse self.length_ms;
        return if (next != null or !heard) .idle else .{ .end = self.length_ms };
    }

    fn nextTime(self: *const Fake) ?u64 {
        if (self.times) |times| return if (self.next_index < times.len) times[self.next_index] else null;
        return if (self.next_ms < self.length_ms) self.next_ms else null;
    }

    fn seekTo(ctx: ?*anyopaque, _: *anyopaque, ms: u64) MediaBackend.Error!void {
        const self = of(ctx);
        self.next_ms = ms;
        self.next_index = 0;
        if (self.times) |times| while (self.next_index < times.len and times[self.next_index] < ms) {
            self.next_index += 1;
        };
        self.audio_ms.store(ms, .release);
        self.sought_ms.store(ms, .release);
        _ = self.seeks.fetchAdd(1, .acq_rel);
    }

    fn setOutput(ctx: ?*anyopaque, _: *anyopaque, value: MediaBackend.Output) void {
        const self = of(ctx);
        self.muted = value.muted;
        self.volume.store(value.volume, .release);
        self.sounds.store(value.playing and !value.muted, .release);
    }

    fn position(ctx: ?*anyopaque, _: *anyopaque) u64 {
        return of(ctx).audio_ms.load(.acquire);
    }

    fn close(ctx: ?*anyopaque, _: *anyopaque) void {
        const self = of(ctx);
        self.sounds.store(false, .release);
        _ = self.closes.fetchAdd(1, .acq_rel);
    }
};
