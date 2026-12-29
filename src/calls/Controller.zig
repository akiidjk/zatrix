//! The call of the app: brings together the rules (`DirectCall`), the media engine, the devices and the
//! signaling of the worker. Belongs to the UI thread. It outlives the shown room but not the session.
//!
//! Nothing here polls. A call moves with the events of the sync, the wake of the engine, a completed
//! action, a click or the next deadline.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Inbox = @import("../Inbox.zig");
const i18n = @import("../i18n.zig");
const CallSettings = @import("../ui/CallSettings.zig");
const DirectCall = @import("DirectCall.zig");
const Devices = @import("Devices.zig");
const MediaEngine = @import("MediaEngine.zig");
const Ringtone = @import("Ringtone.zig");
const Controller = @This();
const Text = []const u8;
const Kind = MediaEngine.DeviceKind;
const gpa = std.heap.c_allocator;

const max_tracks = 16;
/// How long the end of a call stays on the screen.
const farewell_ms = 5_000;
const turn_retry_ms = 60_000;
/// For the hangup of a call that signing out ends.
pub const leave_ms = 2_000;

/// Starts the media engine with the first command. Null means that this build or system has none, and
/// then there are no calls.
pub const Opener = struct {
    ctx: *anyopaque,
    open: *const fn (*anyopaque, std.Io, MediaEngine.Wake) ?MediaEngine,
};

pub const Track = struct {
    id: MediaEngine.TrackId,
    session: MediaEngine.SessionId,
    kind: MediaEngine.TrackKind,
    is_local: bool,
    /// The picture that is shown. A frame borrows it until the next one.
    lease: ?MediaEngine.FrameLease = null,
};

const Env = struct { io: std.Io, worker: *Inbox.Worker, me: Text };
const Sent = struct { id: u64, session: MediaEngine.SessionId, is_critical: bool };

opener: ?Opener = null,
wake: MediaEngine.Wake = .{},
/// Set for the session, by `begin`.
env: ?Env = null,
choices: CallSettings.Choices = .{},
/// Stands in for the clock in tests.
test_now_ms: ?u64 = null,

call: DirectCall = .{ .party_id = "" },
party: ?[32]u8 = null,
engine: ?MediaEngine = null,
devices: Devices = .{},
/// What the engine was told to use.
selected: std.EnumArray(Kind, Devices.Id) = .initFill(.{}),
ringtone: Ringtone = .{},
tracks: std.ArrayList(Track) = .empty,
sends: std.ArrayList(Sent) = .empty,
turn_id: ?u64 = null,
turn_again_at: ?u64 = null,
dismiss_at: ?u64 = null,
/// What the user should know about the running call.
notice: ?Text = null,
/// The call fills the window.
is_full: bool = false,
is_previewing: bool = false,
/// Of the own microphone in the preview, from 0 to 100.
level: u8 = 0,
is_leaving: bool = false,
/// The call of a room has the engine, see `lend`. Only one of them may read its events.
is_lent: bool = false,
/// The call of another account has the devices, so no other can start here.
is_elsewhere: bool = false,
/// An incoming call was accepted while the lobby of a room had the engine. With video, or not.
wants_accept: ?bool = null,
/// Something that is shown changed.
is_dirty: bool = false,

/// Capture has stopped and no picture is left in memory when this returns. What the engine still says
/// is lost. Keeps what does not belong to the session. `takeBack` comes before.
pub fn deinit(self: *Controller, io: std.Io) void {
    std.debug.assert(!self.is_lent);
    self.stopMedia(io);
    self.ringtone.set(.none);
    self.call.deinit();
    self.devices.deinit();
    self.tracks.deinit(gpa);
    self.sends.deinit(gpa);
    self.* = .{
        .opener = self.opener,
        .wake = self.wake,
        .choices = self.choices,
        .test_now_ms = self.test_now_ms,
        .ringtone = self.ringtone,
        // No session of the engine comes twice.
        .call = .{ .party_id = "", .session = self.call.session },
    };
}

fn stopMedia(self: *Controller, io: std.Io) void {
    self.dropTracks(null, null);
    if (!self.is_lent) {
        if (self.engine) |engine| engine.shutdown(io);
        self.engine = null;
    }
    self.is_previewing = false;
    self.level = 0;
    self.is_dirty = true;
}

pub fn isAvailable(self: *const Controller) bool {
    return self.opener != null and self.env != null and !self.is_leaving and !self.is_elsewhere;
}

/// Gives the devices back unless a call needs them. Another account may want them next.
pub fn release(self: *Controller, io: std.Io) void {
    if (self.engine != null and !self.isBusy()) self.stopMedia(io);
}

/// The devices are, or will be, in use.
pub fn isBusy(self: *const Controller) bool {
    return self.is_lent or self.call.isLive() and !self.call.isRinging();
}

/// Hands the engine to the call of a room, which then reads its events alone. Null while a direct call uses
/// it, or without one. `last_session` is the last one of the engine so far, as none may come twice.
pub fn lend(self: *Controller) ?struct { engine: MediaEngine, last_session: MediaEngine.SessionId } {
    if (self.is_lent or self.isBusy()) return null;
    self.setPreview(false);
    const engine = self.ensureEngine() catch return null;
    self.is_lent = true;
    return .{ .engine = engine, .last_session = self.call.session };
}

/// The call of the room is over, holds no picture, and does not touch the engine any more.
pub fn takeBack(self: *Controller, last_session: MediaEngine.SessionId) void {
    if (!self.is_lent) return;
    self.is_lent = false;
    // Also for a call that rings, which got its number meanwhile.
    if (self.call.session <= last_session) self.call.session = last_session + @intFromBool(self.call.isLive());
    self.is_dirty = true;
    const engine = self.engine orelse return;
    // It had devices of its own.
    for (std.enums.values(Kind)) |kind| engine.submit(.{ .select_device = .{ .kind = kind, .id = "" } }) catch {};
    self.selected = .initFill(.{});
    engine.submit(.enumerate) catch return self.stopMedia(self.env.?.io);
    self.selectDevices();
}

/// There is a call to show, also one that just ended.
pub fn isShown(self: *const Controller) bool {
    return self.call.state != .idle and !self.call.isRinging();
}

pub fn nowMs(self: *const Controller) u64 {
    if (self.test_now_ms) |now| return now;
    return @intCast(@max(0, std.Io.Timestamp.now(self.env.?.io, .awake).toMilliseconds()));
}

/// Once at the start of every frame of a session.
pub fn begin(self: *Controller, c: *ui.Context, io: std.Io, worker: *Inbox.Worker, me: Text, choices: CallSettings.Choices) void {
    self.env = .{ .io = io, .worker = worker, .me = me };
    if (self.party == null) self.party = matrix.calls.newId(io);
    if (!std.meta.eql(choices, self.choices)) {
        self.choices = choices;
        self.ringtone.enabled = choices.ringtone;
        self.ringtone.settle();
        self.selectDevices();
    }
    self.poll();
    if (self.is_dirty) c.changed = true;
    self.is_dirty = false;
    if (self.nextDeadline()) |at| c.frameIn(@as(f32, @floatFromInt(at -| self.nowMs())) / 1000);
}

/// Takes what waits, without drawing. For the wake of the engine too, as a hidden window has no frames.
pub fn poll(self: *Controller) void {
    const env = self.env orelse return;
    self.call.party_id = &self.party.?;
    self.takeSignals(env);
    self.takeEvents();
    const now = self.nowMs();
    if (isDue(self.call.nextDeadline(), now)) self.apply(self.call.tick(now));
    if (isDue(self.turn_again_at, now)) {
        self.turn_again_at = null;
        if (self.call.isLive()) self.fetchTurn();
    }
    if (isDue(self.dismiss_at, now)) self.dismiss();
}

fn isDue(at: ?u64, now: u64) bool {
    return now >= at orelse return false;
}

/// Null while nothing waits for the time, as in a quiet call.
pub fn nextDeadline(self: *const Controller) ?u64 {
    var next: ?u64 = self.call.nextDeadline();
    for ([_]?u64{ self.turn_again_at, self.dismiss_at }) |at| if (at) |time| {
        next = @min(next orelse time, time);
    };
    return next;
}

fn takeSignals(self: *Controller, env: Env) void {
    for (env.worker.calls.items) |*batch| {
        defer batch.deinit();
        // Without an engine a call could not be answered. One that rings already still has to end.
        if (!self.isAvailable() and !(self.is_elsewhere and self.call.isLive())) continue;
        const waited: i64 = if (batch.at) |at| @max(0, at.untilNow(env.io, .awake).toMilliseconds()) else 0;
        for (batch.items) |item| {
            const was_ringing = self.call.isRinging();
            self.apply(self.call.receive(self.nowMs(), .{
                .room_id = item.room_id,
                .own_user = env.me,
                .sender = item.sender,
                .call = item.call,
                .age_ms = item.age_ms + waited,
                .relay_only = self.choices.relay_only,
            }));
            if (!was_ringing and self.call.isRinging()) {
                self.dismiss_at = null;
                self.notice = null;
                if (self.isMuted(self.call.room_id)) self.ringtone.silence();
            }
        }
    }
    env.worker.calls.clearRetainingCapacity();
}

fn isMuted(self: *const Controller, room_id: Text) bool {
    return for (self.env.?.worker.rooms.items) |room| {
        if (std.mem.eql(u8, room.id, room_id)) break room.notify_mode == .mute;
    } else false;
}

fn takeEvents(self: *Controller) void {
    if (self.is_lent) return;
    var events: [32]MediaEngine.Event = undefined;
    // An engine that never stops talking must not stop the window.
    for (0..32) |_| {
        const engine = self.engine orelse return;
        const n = engine.drain(&events);
        if (n == 0) return;
        for (events[0..n]) |event| {
            // Its text is gone with the engine.
            if (self.engine == null) return;
            self.take(event);
        }
    }
    self.wake.call();
}

fn take(self: *Controller, event: MediaEngine.Event) void {
    if (event.sessionOf()) |session| {
        const is_current = if (session == 0) self.is_previewing else self.call.isLive() and session == self.call.session;
        if (!is_current) return;
    }
    if (event != .frame_ready and event != .local_candidate) self.is_dirty = true;
    switch (event) {
        .devices => |list| {
            self.devices.update(list);
            self.selectDevices();
        },
        .device_lost => |lost| {
            self.devices.remove(lost.kind, lost.id);
            self.selectDevices();
            if (!self.isBusy()) return;
            const has_other = self.devices.has(lost.kind);
            self.notice = switch (lost.kind) {
                .microphone => if (has_other) i18n.mark("The microphone was disconnected. Zatrix uses another one.") else i18n.mark("The microphone was disconnected. Nobody hears you."),
                .speaker => if (has_other) i18n.mark("The speaker was disconnected. Zatrix uses another one.") else i18n.mark("The speaker was disconnected."),
                .camera => if (has_other) i18n.mark("The camera was disconnected. Zatrix uses another one.") else i18n.mark("The camera was disconnected."),
            };
            if (lost.kind == .camera and !has_other) self.setCamera(false);
        },
        .permission_denied => |denied| self.notice = switch (denied.kind) {
            .microphone => i18n.mark("The system does not let Zatrix use the microphone."),
            .camera => i18n.mark("The system does not let Zatrix use the camera."),
            .screen => i18n.mark("The screen is not shared."),
        },
        .track_added => |track| {
            if (self.tracks.items.len < max_tracks) self.tracks.append(gpa, .{ .id = track.track, .session = track.session, .kind = if (track.is_local) track.kind else self.call.kindOf(track.stream, track.kind), .is_local = track.is_local }) catch {};
        },
        .track_removed => |gone| for (self.tracks.items, 0..) |*track, index| if (track.id == gone.track) {
            if (track.lease) |*lease| lease.release();
            _ = self.tracks.orderedRemove(index);
            break;
        },
        .frame_ready => |ready| for (self.tracks.items) |*track| if (track.id == ready.track) {
            const next = self.engine.?.acquire(track.id) orelse break;
            if (track.lease) |*old| old.release();
            track.lease = next;
            self.is_dirty = true;
            break;
        },
        .active_speakers => |loud| if (loud.session == 0) {
            self.level = 0;
            for (loud.speakers) |speaker| self.level = @min(100, @max(self.level, speaker.level));
        },
        else => {},
    }
    self.apply(self.call.media(self.nowMs(), event));
    if (event == .failed and event.failed.reason == .unavailable) {
        // The next call starts another one.
        if (self.is_previewing) self.fail();
        self.stopMedia(self.env.?.io);
    }
}

/// How the call is named: by its room, which is a chat of two.
pub fn title(self: *const Controller) Text {
    if (self.env) |env| for (env.worker.rooms.items) |room| {
        if (std.mem.eql(u8, room.id, self.call.room_id)) return room.title;
    };
    return self.call.peer;
}

/// The picture of that room, which for a chat of two is the one of the other person.
pub fn avatarUrl(self: *const Controller) ?Text {
    const env = self.env orelse return null;
    return for (env.worker.rooms.items) |room| {
        if (std.mem.eql(u8, room.id, self.call.room_id)) break room.avatar_url;
    } else null;
}

/// The newest picture of a kind, of the call or of the preview.
pub fn find(self: *const Controller, kind: MediaEngine.TrackKind, is_local: bool) ?*const Track {
    return for (self.tracks.items) |*found| {
        if (found.kind == kind and found.is_local == is_local) break found;
    } else null;
}

/// Gives back the pictures. Null stands for all.
fn dropTracks(self: *Controller, kind: ?MediaEngine.TrackKind, is_local: ?bool) void {
    var kept: usize = 0;
    for (self.tracks.items) |*found| {
        if ((kind orelse found.kind) != found.kind or (is_local orelse found.is_local) != found.is_local) {
            self.tracks.items[kept] = found.*;
            kept += 1;
        } else if (found.lease) |*lease| lease.release();
    }
    self.tracks.shrinkRetainingCapacity(kept);
}

/// Does what an input of the call asks for.
fn apply(self: *Controller, result: DirectCall.Error!void) void {
    const now = self.nowMs();
    result catch {
        // A call that lost an event cannot go on.
        self.call.mediaFailed(now) catch {};
        if (self.call.isLive()) return self.abandon();
    };
    var wants_turn = false;
    const failure: ?enum { media, signal } = for (self.call.effects.items) |effect| switch (effect) {
        .fetch_turn => wants_turn = true,
        .media => |command| self.submit(command) catch break .media,
        .signal => |content| if (!self.send(content)) break .signal,
        .ring => |ring| {
            self.ringtone.set(ring);
            self.is_dirty = true;
        },
        .ended => |reason| self.ended(reason),
    } else null;
    if (failure) |what| return self.apply(switch (what) {
        .media => self.call.mediaFailed(now),
        .signal => self.call.signalFailed(now, .other),
    });
    if (wants_turn) self.fetchTurn();
}

/// Without memory for a proper end.
fn abandon(self: *Controller) void {
    self.stopMedia(self.env.?.io);
    self.ringtone.set(.none);
    const session = self.call.session;
    self.call.deinit();
    self.call.session = session;
}

fn submit(self: *Controller, wanted: MediaEngine.Command) MediaEngine.Error!void {
    switch (wanted) {
        // The engine wipes the pictures.
        .close => self.dropTracks(null, null),
        .stop_share => self.dropTracks(.screen, true),
        .set_enabled => |set| if (!set.enabled and set.kind != .microphone) self.dropTracks(set.kind, true),
        .open_peer => {
            self.setPreview(false);
            _ = try self.ensureEngine();
        },
        else => {},
    }
    if (self.is_lent) return if (wanted == .close) {} else error.Unavailable;
    const engine = self.engine orelse return if (wanted == .close) {} else error.Closed;
    engine.submit(wanted) catch |err| if (wanted != .close) return err;
}

fn ensureEngine(self: *Controller) MediaEngine.Error!MediaEngine {
    if (self.is_lent or self.is_elsewhere) return error.Unavailable;
    if (self.engine) |engine| return engine;
    if (!self.isAvailable()) return error.Unavailable;
    const opener = self.opener.?;
    const engine = opener.open(opener.ctx, self.env.?.io, self.wake) orelse return error.Unavailable;
    self.engine = engine;
    self.selected = .initFill(.{});
    engine.submit(.enumerate) catch |err| {
        self.stopMedia(self.env.?.io);
        return err;
    };
    // What it has comes later, but a call uses the devices at once.
    self.selectDevices();
    return engine;
}

/// Tells the engine what the user wants, or the default while that is not there.
fn selectDevices(self: *Controller) void {
    if (self.is_lent) return;
    const engine = self.engine orelse return;
    for (std.enums.values(Kind)) |kind| {
        const id = self.choices.device(kind);
        const wanted = if (self.devices.is_known) self.devices.effective(kind, id.text()) else id.text();
        if (std.mem.eql(u8, wanted, self.selected.getPtr(kind).text())) continue;
        engine.submit(.{ .select_device = .{ .kind = kind, .id = wanted } }) catch {
            // It is not plugged in, and the engine keeps the default.
            continue;
        };
        self.selected.set(kind, Devices.Id.init(wanted).?);
    }
}

/// For the settings, which show the devices without a call.
pub fn findDevices(self: *Controller) void {
    if (self.engine == null) _ = self.ensureEngine() catch {};
}

/// Looks again, for what was plugged in meanwhile.
pub fn refreshDevices(self: *Controller) void {
    const engine = self.engine orelse return self.findDevices();
    if (self.is_lent) return;
    engine.submit(.enumerate) catch self.stopMedia(self.env.?.io);
}

fn send(self: *Controller, content: matrix.calls.Content) bool {
    const env = self.env.?;
    const is_critical = content.message == .invite or content.message == .answer;
    self.sends.ensureUnusedCapacity(gpa, 1) catch return !is_critical;
    const id = env.worker.submit(.{ .send_call = .{ .room_id = self.call.room_id, .content = content } }) orelse return !is_critical;
    self.sends.appendAssumeCapacity(.{ .id = id, .session = self.call.session, .is_critical = is_critical });
    self.is_dirty = true;
    return true;
}

fn fetchTurn(self: *Controller) void {
    self.turn_id = self.env.?.worker.submit(.get_turn);
    if (self.turn_id == null) self.apply(self.call.turn(self.nowMs(), &.{}));
}

fn ended(self: *Controller, reason: DirectCall.EndReason) void {
    self.dropTracks(null, null);
    self.is_dirty = true;
    self.turn_id = null;
    self.turn_again_at = null;
    // Not after glare, where the call of the peer takes over.
    self.dismiss_at = if (reason == .glare) null else self.nowMs() + if (isQuiet(reason, self.call.is_outgoing)) 0 else @as(u64, farewell_ms);
}

/// Whether the user knows already, or has the card in the timeline.
fn isQuiet(reason: DirectCall.EndReason, is_outgoing: bool) bool {
    return switch (reason) {
        .local_hangup, .answered_elsewhere, .glare, .missed => true,
        .rejected => !is_outgoing,
        else => false,
    };
}

pub fn dismiss(self: *Controller) void {
    self.dismiss_at = null;
    if (self.call.isLive()) return;
    self.call.dismiss();
    self.is_full = false;
    self.notice = null;
    self.is_dirty = true;
}

/// True if the action was one of a call. The caller still frees it.
pub fn complete(self: *Controller, action: *const Inbox.Action) bool {
    switch (action.request) {
        .get_turn => {
            if (self.turn_id != action.id) return true;
            self.turn_id = null;
            const now = self.nowMs();
            const relay = if (action.outcome.? == .turn) action.outcome.?.turn else null;
            if (relay) |found| if (found.ttl_ms > 0) {
                // Before the credentials end, as a lost connection needs them.
                self.turn_again_at = now +| @max(found.ttl_ms / 5 *| 4, turn_retry_ms);
            };
            // Older credentials may still be good.
            if (relay == null and self.call.is_open) {
                self.turn_again_at = now + turn_retry_ms;
                return true;
            }
            const servers = if (relay) |found| found.servers else &.{};
            if (self.call.relay_only and !DirectCall.hasRelay(servers)) self.notice = i18n.mark("Your homeserver offers no relay, and your settings allow no other way.");
            self.apply(self.call.turn(now, servers));
            return true;
        },
        .send_call => {
            const sent = for (self.sends.items, 0..) |sent, index| {
                if (sent.id == action.id) break self.sends.orderedRemove(index);
            } else return true;
            if (action.outcome.? != .failed or sent.session != self.call.session) return true;
            const is_encryption = Inbox.CallSignaling.isEncryptionFailure(action.outcome.?.failed.kind);
            if (is_encryption or sent.is_critical) self.apply(self.call.signalFailed(self.nowMs(), if (is_encryption) .encryption else .other));
            return true;
        },
        else => return false,
    }
}

pub fn place(self: *Controller, room_id: Text, peer: Text, video: bool) void {
    if (!self.isAvailable() or self.is_lent or self.call.isLive()) return;
    self.dismiss();
    const env = self.env.?;
    const call_id = matrix.calls.newId(env.io);
    self.is_full = true;
    self.call.party_id = &self.party.?;
    self.apply(self.call.place(self.nowMs(), .{
        .room_id = room_id,
        .own_user = env.me,
        .peer = peer,
        .call_id = &call_id,
        .video = video,
        .camera = !self.choices.camera_off,
        .relay_only = self.choices.relay_only,
    }));
}

/// Waits for `takeBack` if a room has the engine.
pub fn accept(self: *Controller, video: bool) void {
    if (self.is_elsewhere) return;
    self.wants_accept = if (self.is_lent) video else null;
    self.is_dirty = true;
    if (self.is_lent) return;
    self.is_full = true;
    _ = self.call.accept(self.nowMs(), video) catch |err| return self.apply(err);
    self.apply({});
}

/// Ends the call, or declines the one that rings.
pub fn hangup(self: *Controller) void {
    self.apply(self.call.hangup(self.nowMs()));
}

pub fn setMuted(self: *Controller, muted: bool) void {
    self.apply(self.call.setMuted(muted));
}

pub fn setCamera(self: *Controller, on: bool) void {
    self.apply(self.call.setCamera(on));
}

pub fn setHeld(self: *Controller, held: bool) void {
    self.apply(self.call.setHeld(held));
}

pub fn setSharing(self: *Controller, on: bool) void {
    self.apply(self.call.setSharing(on));
}

/// Shows the camera and the level of the microphone, and only here. Not during a call.
pub fn setPreview(self: *Controller, on: bool) void {
    if (on == self.is_previewing or on and (self.isBusy() or self.is_elsewhere)) return;
    if (on) {
        const engine = self.ensureEngine() catch return self.fail();
        engine.submit(.{ .preview = .{ .enabled = true } }) catch return self.fail();
    } else if (self.engine) |engine| {
        self.dropTracks(null, null);
        engine.submit(.{ .preview = .{ .enabled = false } }) catch self.stopMedia(self.env.?.io);
    }
    self.is_previewing = on;
    self.level = 0;
    self.notice = null;
    self.is_dirty = true;
}

fn fail(self: *Controller) void {
    self.notice = i18n.mark("The devices could not be opened.");
}

/// Signing out: stops the media now and tells the peer. True while the hangup is on its way, for at
/// most `leave_ms`.
pub fn leave(self: *Controller) bool {
    const env = self.env orelse return false;
    self.stopMedia(env.io);
    if (self.call.isLive()) self.hangup();
    self.is_leaving = true;
    return self.isSending();
}

pub fn isSending(self: *const Controller) bool {
    return self.sends.items.len > 0;
}
