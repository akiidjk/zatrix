//! One call in one room: what the user wants, what the servers said and what the media engine does. The
//! thread of the UI owns it. Requests go out as a `Task` that a worker performs, and their results come back
//! through `complete`, so nothing here waits. `now_ms` is the time since the epoch.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const contracts = @import("RtcContracts.zig");
const RtcAuth = @import("../client/RtcAuth.zig");
const RtcDiscovery = @import("../client/RtcDiscovery.zig");
const RtcKeys = @import("RtcKeys.zig");
const RtcMembership = @import("../client/RtcMembership.zig");
const RtcRoom = @import("RtcRoom.zig");
const RtcRoster = @import("RtcRoster.zig");
const RtcSession = @This();
const rtc = contracts.rtc;
const MediaEngine = contracts.MediaEngine;
const TrackKind = MediaEngine.TrackKind;
const TrackId = MediaEngine.TrackId;
const Allocator = std.mem.Allocator;
const Text = []const u8;

/// Of a room, as far as the sync tells.
pub const Room = struct {
    id: Text,
    name: Text,
    encryption: RtcKeys.Encryption,
    in_room: bool = true,
    /// The power level allows the membership event.
    can_take_part: bool = true,
    /// Without one, only the older membership is possible.
    slot: ?rtc.Slot = null,

    pub fn access(self: Room) RtcRoom.Access {
        const plain_slot = if (self.slot) |slot| if (slot.mechanism(self.encryption != .none)) |_| true else |_| false else true;
        return .{ .in_room = self.in_room, .can_take_part = self.can_take_part, .is_open = plain_slot, .can_encrypt = RtcKeys.canJoin(self.encryption) };
    }
};

pub const Task = struct {
    id: u64,
    /// Owns all of `job`.
    arena: std.heap.ArenaAllocator,
    job: Job,

    pub const Job = union(enum) {
        discover,
        authorize: RtcAuth.Request,
        membership: struct { profile: RtcMembership.Profile, op: RtcMembership.Op },
    };

    pub fn deinit(self: *Task) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Result = union(enum) {
    discovered: RtcDiscovery.Outcome,
    authorized: RtcAuth.Outcome,
    membership: RtcMembership.Answer,
    /// The worker could not do it.
    failed,

    /// Zeroes the token, if there is one.
    pub fn deinit(self: *Result, allocator: Allocator) void {
        switch (self.*) {
            .discovered => |*outcome| outcome.deinit(),
            .authorized => |*outcome| outcome.deinit(allocator),
            .membership, .failed => {},
        }
        self.* = undefined;
    }
};

pub const Participant = struct {
    /// Its name on the SFU.
    identity: []u8,
    /// Of the member with that name. Null for a stranger, of whom nothing is played or shown.
    user_id: ?[]u8 = null,
    seen_ms: u64,
    /// They are a stranger for so long that the user was told.
    is_reported: bool = false,
    tracks: std.EnumArray(TrackKind, ?TrackId) = .initFill(null),
    /// What the engine was asked to receive.
    subscribed: std.EnumSet(TrackKind) = .empty,
    /// What the grid shows.
    visible: std.EnumSet(TrackKind) = .empty,
    level: u8 = 0,
};

pub const Notice = union(enum) {
    permission_denied: TrackKind,
    device_lost: MediaEngine.DeviceKind,

    pub fn text(self: Notice) Text {
        return switch (self) {
            .permission_denied => |kind| switch (kind) {
                .microphone => i18n.mark("Zatrix may not use the microphone. Allow it in the settings of the system."),
                .camera => i18n.mark("Zatrix may not use the camera. Allow it in the settings of the system."),
                .screen => i18n.mark("The screen is not shared."),
            },
            .device_lost => |kind| switch (kind) {
                .microphone => i18n.mark("The microphone is gone."),
                .speaker => i18n.mark("The speaker is gone."),
                .camera => i18n.mark("The camera is gone."),
            },
        };
    }
};

/// The sync can be behind the SFU for a moment, so a stranger is only reported after this.
const stranger_grace_ms = 3_000;
const max_participants = 512;
const retry_ms = 2_000;

allocator: Allocator,
io: std.Io,
engine: ?MediaEngine,
user_id: Text,
device_id: Text,
policy: RtcDiscovery.Policy = .public,
/// Of `room`.
arena: std.heap.ArenaAllocator.State = .{},
room: ?Room = null,
machine: RtcRoom = .{},
roster: RtcRoster,
keys: RtcKeys = .{},
found: ?RtcDiscovery.Found = null,
/// One of `found`.
transport: ?rtc.LiveKit = null,
mode: rtc.MembershipMode = .legacy_state,
member: RtcMembership = .init(.legacy_state, false, .{}),
/// The name of this device in the call. Sticky memberships need a new one every time.
member_id: ?[]u8 = null,
/// Zero without a connection.
media: MediaEngine.SessionId = 0,
last_media: MediaEngine.SessionId = 0,
participants: std.ArrayList(Participant) = .empty,
/// Remote user IDs locally muted by this user during the current call.
muted_peers: std.StringHashMapUnmanaged(void) = .empty,
local: std.EnumArray(TrackKind, ?TrackId) = .initFill(null),
microphone: bool = true,
camera: bool = false,
sharing: bool = false,
preview: bool = false,
preview_track: ?TrackId = null,
devices: std.ArrayList(MediaEngine.Device) = .empty,
device_arena: std.heap.ArenaAllocator.State = .{},
selected: std.EnumMap(MediaEngine.DeviceKind, []const u8) = .{},
notice: ?Notice = null,
/// The request to make next, and when.
wants: ?struct { job: enum { discover, authorize }, at: u64 } = null,
last_task: u64 = 0,
connecting: ?u64 = null,
publishing: ?struct { id: u64, op: RtcMembership.Op } = null,

/// `user_id` and `device_id` are borrowed.
pub fn init(allocator: Allocator, io: std.Io, engine: ?MediaEngine, user_id: Text, device_id: Text) RtcSession {
    return .{ .allocator = allocator, .io = io, .engine = engine, .user_id = user_id, .device_id = device_id, .roster = .init(allocator) };
}

pub fn deinit(self: *RtcSession) void {
    self.signOut(0);
    self.roster.deinit();
    self.keys.deinit();
    self.participants.deinit(self.allocator);
    self.clearMutedPeers();
    self.muted_peers.deinit(self.allocator);
    self.devices.deinit(self.allocator);
    promoted(self.allocator, &self.device_arena).deinit();
    promoted(self.allocator, &self.arena).deinit();
    self.* = undefined;
}

fn promoted(allocator: Allocator, state: *std.heap.ArenaAllocator.State) std.heap.ArenaAllocator {
    defer state.* = .{};
    return state.promote(allocator);
}

pub fn isActive(self: *const RtcSession) bool {
    return self.machine.isActive();
}

/// The call of this room, in whatever state.
pub fn isIn(self: *const RtcSession, room_id: Text) bool {
    return self.machine.state != .idle and std.mem.eql(u8, (self.room orelse return false).id, room_id);
}

/// Shows the lobby of a room. Only one call can be open. Nobody learns of it.
pub fn open(self: *RtcSession, room: Room, now_ms: u64) error{ Busy, OutOfMemory }!void {
    if (self.machine.state != .idle and self.machine.state != .failed) return error.Busy;
    try self.setRoom(room);
    self.roster.deinit();
    self.roster = .init(self.allocator);
    self.notice = null;
    self.feed(.open, now_ms);
    self.submit(.enumerate) catch {};
}

fn setRoom(self: *RtcSession, room: Room) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    var copy = room;
    copy.id = try arena.allocator().dupe(u8, room.id);
    copy.name = try arena.allocator().dupe(u8, room.name);
    if (room.slot) |slot| copy.slot = .{ .id = try arena.allocator().dupe(u8, slot.id), .application = if (slot.application) |text| try arena.allocator().dupe(u8, text) else null, .encryption = slot.encryption };
    promoted(self.allocator, &self.arena).deinit();
    self.arena = arena.state;
    self.room = copy;
}

/// The sync has news about the room. This ends the call if the room does not allow it any more.
pub fn roomChanged(self: *RtcSession, room: Room, now_ms: u64) Allocator.Error!void {
    if (self.room == null or !std.mem.eql(u8, self.room.?.id, room.id)) return;
    try self.setRoom(room);
    if (!room.in_room) self.roster.removeUser(self.user_id);
    self.feed(.{ .access_changed = room.access() }, now_ms);
}

/// Why Join is not possible, or null if it is.
pub fn refusal(self: *const RtcSession) ?Text {
    if (self.engine == null) return i18n.mark("This version of Zatrix has no support for calls.");
    return if ((self.room orelse return i18n.mark("Open a room first.")).access().refusal()) |reason| reason.text() else null;
}

pub fn join(self: *RtcSession, now_ms: u64) void {
    if (self.engine == null) return;
    self.feed(.{ .join = (self.room orelse return).access() }, now_ms);
}

pub fn cancel(self: *RtcSession, now_ms: u64) void {
    self.feed(.cancel, now_ms);
}

pub fn leave(self: *RtcSession, now_ms: u64) void {
    self.feed(.leave, now_ms);
}

/// Ends everything at once. The delayed leave on the server tells the room.
pub fn signOut(self: *RtcSession, now_ms: u64) void {
    self.feed(.signed_out, now_ms);
    self.keys.wipe();
    self.forget();
}

/// Of the last join.
fn forget(self: *RtcSession) void {
    self.wants = null;
    self.connecting = null;
    self.publishing = null;
    self.transport = null;
    self.member.abandon();
    if (self.found) |*found| found.deinit();
    self.found = null;
    if (self.member_id) |id| self.allocator.free(id);
    self.member_id = null;
    self.clearMutedPeers();
    self.roster.setOwn(null) catch unreachable; // It copies nothing.
}

fn clearMutedPeers(self: *RtcSession) void {
    var iter = self.muted_peers.keyIterator();
    while (iter.next()) |key| self.allocator.free(key.*);
    self.muted_peers.clearRetainingCapacity();
}

pub fn isPeerMuted(self: *const RtcSession, user_id: Text) bool {
    return self.muted_peers.contains(user_id);
}

pub fn setPeerMuted(self: *RtcSession, user_id: Text, muted: bool) void {
    if (muted) {
        if (self.muted_peers.contains(user_id)) return;
        const copy = self.allocator.dupe(u8, user_id) catch return;
        self.muted_peers.put(self.allocator, copy, {}) catch {
            self.allocator.free(copy);
            return;
        };
    } else if (self.muted_peers.fetchRemove(user_id)) |removed| {
        self.allocator.free(removed.key);
    } else return;
    self.trust() catch {};
}

fn submit(self: *RtcSession, command: MediaEngine.Command) MediaEngine.Error!void {
    return (self.engine orelse return error.Unavailable).submit(command);
}

fn feed(self: *RtcSession, input: RtcRoom.Input, now_ms: u64) void {
    // An input that comes too late means nothing any more.
    const effects = self.machine.apply(input, now_ms) catch return;
    if (effects.stop_publication and self.media != 0) {
        self.submit(.{ .set_enabled = .{ .session = self.media, .kind = .microphone, .enabled = false } }) catch {};
        self.submit(.{ .set_enabled = .{ .session = self.media, .kind = .camera, .enabled = false } }) catch {};
        if (self.sharing) self.submit(.{ .stop_share = .{ .session = self.media } }) catch {};
        self.sharing = false;
    }
    if (effects.disconnect) self.disconnect();
    if (effects.wipe_credentials) {
        // They are gone since `connect`. Those that are on their way are zeroed when they arrive.
        self.connecting = null;
        self.wants = null;
    }
    if (effects.stop_preview) self.setPreview(false);
    if (effects.abandon_membership) {
        self.member.abandon();
        self.publishing = null;
    }
    if (effects.leave_membership) {
        // A sticky leave is a message, which must not go out in plain text.
        if (self.mode == .sticky and self.room.?.encryption != .none) self.member.abandon() else self.member.leave(now_ms);
        if (self.member.state != .leaving) return self.feed(.left, now_ms);
    }
    if (effects.discover) {
        self.forget();
        self.wants = .{ .job = .discover, .at = now_ms };
    }
    if (effects.authorize) {
        if (self.member_id == null or self.member.state == .idle or self.member.state == .lost) self.name() catch return self.feed(.{ .failed = .membership_failed }, now_ms);
        self.wants = .{ .job = .authorize, .at = now_ms };
    }
    if (effects.publish_membership) {
        self.member = .init(self.mode, self.found.?.features.delayed != null, .{});
        self.member.join(now_ms);
    }
    if (effects.enable_publication) {
        self.publish(.microphone, self.microphone);
        self.publish(.camera, self.camera);
    }
}

/// A new name for this device.
fn name(self: *RtcSession) Allocator.Error!void {
    const id = switch (self.mode) {
        .legacy_state => try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ self.user_id, self.device_id }),
        .sticky => id: {
            var random: [16]u8 = undefined;
            self.io.random(&random);
            break :id try std.fmt.allocPrint(self.allocator, "{x}", .{&random});
        },
    };
    if (self.member_id) |old| self.allocator.free(old);
    self.member_id = id;
    try self.roster.setOwn(id);
}

fn disconnect(self: *RtcSession) void {
    if (self.media != 0) self.submit(.{ .disconnect_sfu = .{ .session = self.media } }) catch {};
    self.media = 0;
    self.local = .initFill(null);
    for (self.participants.items) |*participant| self.freeParticipant(participant);
    self.participants.clearRetainingCapacity();
    self.roster.has_screen_share = false;
}

fn freeParticipant(self: *RtcSession, participant: *Participant) void {
    self.allocator.free(participant.identity);
    if (participant.user_id) |id| self.allocator.free(id);
}

/// The next request, if one is due. The caller frees it, and brings the answer to `complete`.
pub fn takeTask(self: *RtcSession, now_ms: u64) Allocator.Error!?Task {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    if (self.wants) |wants| if (self.connecting == null and wants.at <= now_ms) {
        const job: Task.Job = switch (wants.job) {
            .discover => .discover,
            .authorize => .{ .authorize = .{
                .transport = try copyOf(a, self.transport.?),
                .trusted = trusted: {
                    const items = self.found.?.transports.items;
                    var copies: std.ArrayList(rtc.Transport) = try .initCapacity(a, items.len);
                    for (items) |item| if (item == .livekit) copies.appendAssumeCapacity(.{ .livekit = try copyOf(a, item.livekit) });
                    break :trusted copies.items;
                },
                .tokens = self.found.?.features.tokens,
                .room_id = try a.dupe(u8, self.room.?.id),
                .slot_id = contracts.names.room_slot,
                .member_id = try a.dupe(u8, self.member_id.?),
                .device_id = try a.dupe(u8, self.device_id),
                .policy = self.policy,
            } },
        };
        self.wants = null;
        self.last_task += 1;
        self.connecting = self.last_task;
        return .{ .id = self.last_task, .arena = arena, .job = job };
    };
    if (self.publishing != null or now_ms < (self.member.nextDeadline() orelse return null)) return null;
    const profile: RtcMembership.Profile = .{
        .mode = self.mode,
        .delayed = self.found.?.features.delayed,
        .sticky = self.found.?.features.sticky,
        .room_id = try a.dupe(u8, self.room.?.id),
        .user_id = try a.dupe(u8, self.user_id),
        .device_id = try a.dupe(u8, self.device_id),
        .slot_id = contracts.names.room_slot,
        .member_id = try a.dupe(u8, self.member_id.?),
        .transport = try copyOf(a, self.transport.?),
    };
    self.observe();
    const op = self.member.next(now_ms) orelse {
        arena.deinit();
        return null;
    };
    self.last_task += 1;
    self.publishing = .{ .id = self.last_task, .op = op };
    return .{ .id = self.last_task, .arena = arena, .job = .{ .membership = .{ .profile = profile, .op = op } } };
}

fn copyOf(a: Allocator, transport: rtc.LiveKit) Allocator.Error!rtc.LiveKit {
    var copy = transport;
    inline for (.{ "url", "service_url", "server_name", "alias" }) |field| if (@field(copy, field)) |text| {
        @field(copy, field) = try a.dupe(u8, text);
    };
    return copy;
}

/// The server knows when this device joined, and a renewal has to repeat it.
fn observe(self: *RtcSession) void {
    if (self.mode != .legacy_state or !self.member.is_member) return;
    for (self.roster.entries.items) |entry| {
        if (entry.member.mode == .legacy_state and std.mem.eql(u8, entry.member.member_id, self.member_id.?)) self.member.created_ts = entry.member.created_ts;
    }
}

/// Takes over `result`. One that nobody waits for any more is zeroed and dropped.
pub fn complete(self: *RtcSession, id: u64, result: Result, now_ms: u64) void {
    var owned = result;
    if (self.publishing) |publishing| if (publishing.id == id) {
        self.publishing = null;
        self.member.complete(publishing.op, if (owned == .membership) owned.membership else .network, now_ms);
        owned.deinit(self.allocator);
        return self.followMember(now_ms);
    };
    defer owned.deinit(self.allocator);
    if (self.connecting == null or self.connecting.? != id) return;
    self.connecting = null;
    switch (owned) {
        .discovered => |*outcome| switch (outcome.*) {
            .failed => |failure| self.feed(.{ .failed = switch (failure) {
                .unavailable => if (self.roster.entries.items.len > 0) .untrusted_transport else .no_transport,
                .refused => .authorization_refused,
                .network, .invalid => .network,
            } }, now_ms),
            .found => |found| {
                self.found = found;
                outcome.* = .{ .failed = .unavailable };
                self.choose();
                self.feed(.discovered, now_ms);
            },
        },
        .authorized => |*outcome| switch (outcome.*) {
            .failed => |failure| switch (failure) {
                // The call has some time to come back.
                .network, .rate_limited => if (self.machine.state == .reconnecting) {
                    self.wants = .{ .job = .authorize, .at = now_ms + retry_ms };
                } else self.feed(.{ .failed = .network }, now_ms),
                .untrusted, .unsafe_address, .redirected => self.feed(.{ .failed = .untrusted_transport }, now_ms),
                .refused, .invalid => self.feed(.{ .failed = .authorization_refused }, now_ms),
            },
            .credentials => |credentials| {
                // They go to the engine alone, and are zeroed when this returns.
                self.last_media += 1;
                self.submit(.{ .connect_sfu = .{ .session = self.last_media, .url = credentials.url, .token = credentials.jwt } }) catch |err| return self.feed(.{ .failed = if (err == error.Unavailable) .no_media else .media_failed }, now_ms);
                self.media = self.last_media;
                self.feed(.authorized, now_ms);
            },
        },
        .membership => {},
        .failed => self.feed(.{ .failed = .network }, now_ms),
    }
}

/// The SFU of whoever is there the longest, if the homeserver offers it too. Otherwise its first one.
fn choose(self: *RtcSession) void {
    const items = self.found.?.transports.items;
    self.transport = for (items) |item| {
        if (item == .livekit) break item.livekit;
    } else return;
    var has_legacy = false;
    var oldest: ?rtc.Membership = null;
    for (self.roster.entries.items) |entry| {
        if (entry.left) continue;
        has_legacy = has_legacy or entry.member.mode == .legacy_state;
        if (entry.member.transports.len > 0 and (oldest == null or entry.member.created_ts < oldest.?.created_ts)) oldest = entry.member;
    }
    if (oldest) |member| for (items) |item| if (item == .livekit and RtcDiscovery.isTrusted(item.livekit, member.transports)) {
        self.transport = item.livekit;
        break;
    };
    const slot = self.room.?.slot;
    self.mode = self.found.?.features.membership(slot != null and slot.?.application != null, has_legacy);
}

fn followMember(self: *RtcSession, now_ms: u64) void {
    switch (self.member.state) {
        .joined => if (!self.machine.is_member) self.feed(.membership_published, now_ms),
        .lost => self.feed(.membership_lost, now_ms),
        .failed => self.feed(.{ .failed = .membership_failed }, now_ms),
        .left => self.feed(.left, now_ms),
        .idle, .joining, .leaving => {},
    }
}

/// Does what is due, and reads what the engine has to say. Call it before each frame, and at `nextDeadline`.
pub fn update(self: *RtcSession, now_ms: u64) void {
    if (self.engine) |engine| {
        var events: [32]MediaEngine.Event = undefined;
        // There is an end to it, whatever the engine does.
        for (0..32) |_| {
            const n = engine.drain(&events);
            for (events[0..n]) |event| self.handle(event, now_ms) catch {};
            if (n < events.len) break;
        }
    }
    _ = self.roster.expire(now_ms);
    self.feed(.tick, now_ms);
    self.trust() catch {};
    for (self.participants.items) |*participant| participant.is_reported = participant.user_id == null and now_ms >= participant.seen_ms + stranger_grace_ms;
}

fn handle(self: *RtcSession, event: MediaEngine.Event, now_ms: u64) Allocator.Error!void {
    if (event == .devices) return self.setDevices(event.devices);
    if (event == .device_lost) {
        self.notice = .{ .device_lost = event.device_lost.kind };
        return;
    }
    const session = event.sessionOf().?;
    if (session == 0) return switch (event) {
        .track_added => |track| self.preview_track = if (self.preview and track.kind == .camera) track.track else null,
        .track_removed => |track| if (self.preview_track == track.track) {
            self.preview_track = null;
        },
        .permission_denied => |denied| {
            // Without the camera there is nothing to show, and the microphone has to be off too.
            if (denied.kind == .camera) self.setPreview(false);
            self.notice = .{ .permission_denied = denied.kind };
        },
        .failed, .closed => {
            self.preview = false;
            self.preview_track = null;
        },
        else => {},
    };
    // Of a connection that was closed already.
    if (session != self.media) return;
    switch (event) {
        .connection => |connection| switch (connection.state) {
            .connected => self.feed(.media_connected, now_ms),
            .connecting => self.feed(.media_reconnecting, now_ms),
            .disconnected, .failed => self.feed(.media_lost, now_ms),
        },
        // A helper without WebRTC will not find it with the next try. One that worked before may have crashed.
        .failed => |failed| self.feed(if (failed.reason == .unavailable and self.machine.state == .joining) .{ .failed = .no_media } else .media_lost, now_ms),
        .closed => self.feed(.media_lost, now_ms),
        .permission_denied => |denied| {
            self.notice = .{ .permission_denied = denied.kind };
            switch (denied.kind) {
                .microphone => self.microphone = false,
                .camera => self.camera = false,
                .screen => self.sharing = false,
            }
        },
        .participant_joined => |joined| _ = try self.participantOf(joined.participant, now_ms),
        .participant_left => |left| if (self.find(left.participant)) |index| {
            var participant = self.participants.orderedRemove(index);
            self.freeParticipant(&participant);
        },
        .track_added => |track| {
            if (track.is_local) return self.local.set(track.kind, track.track);
            const participant = try self.participantOf(track.participant, now_ms) orelse return;
            participant.tracks.set(track.kind, track.track);
        },
        .track_removed => |track| {
            for (std.enums.values(TrackKind)) |kind| {
                if (self.local.get(kind) == track.track) self.local.set(kind, null);
                for (self.participants.items) |*participant| if (participant.tracks.get(kind) == track.track) {
                    participant.tracks.set(kind, null);
                    participant.subscribed.remove(kind);
                };
            }
        },
        .active_speakers => |active| {
            for (self.participants.items) |*participant| participant.level = 0;
            for (active.speakers) |speaker| if (self.find(speaker.participant)) |index| {
                self.participants.items[index].level = speaker.level;
            };
        },
        else => {},
    }
}

fn find(self: *const RtcSession, identity: Text) ?usize {
    for (self.participants.items, 0..) |participant, index| if (std.mem.eql(u8, participant.identity, identity)) return index;
    return null;
}

fn participantOf(self: *RtcSession, identity: Text, now_ms: u64) Allocator.Error!?*Participant {
    if (self.find(identity)) |index| return &self.participants.items[index];
    if (identity.len == 0 or self.participants.items.len >= max_participants) return null;
    try self.participants.ensureUnusedCapacity(self.allocator, 1);
    self.participants.appendAssumeCapacity(.{ .identity = try self.allocator.dupe(u8, identity), .seen_ms = now_ms });
    return &self.participants.items[self.participants.items.len - 1];
}

/// Receives sound of the members of the call, and those of their pictures that are looked at.
fn trust(self: *RtcSession) Allocator.Error!void {
    if (self.media == 0) return;
    var shares = self.sharing;
    for (self.participants.items) |*participant| {
        const found = self.roster.match(participant.identity);
        const member = if (found) |member| if (self.keys.canDecrypt(self.room.?.encryption, member.member_id)) member else null else null;
        if (member == null or participant.user_id == null or !std.mem.eql(u8, participant.user_id.?, member.?.sender)) {
            const copy = if (member) |known| try self.allocator.dupe(u8, known.sender) else null;
            if (participant.user_id) |old| self.allocator.free(old);
            participant.user_id = copy;
        }
        shares = shares or member != null and participant.tracks.get(.screen) != null;
        for (std.enums.values(TrackKind)) |kind| {
            const wanted = member != null and participant.tracks.get(kind) != null and
                (kind != .microphone or !self.isPeerMuted(member.?.sender)) and
                (kind == .microphone or participant.visible.contains(kind));
            if (wanted == participant.subscribed.contains(kind)) continue;
            // It is tried again with the next frame.
            self.submit(.{ .set_subscription = .{ .session = self.media, .participant = participant.identity, .kind = kind, .subscribed = wanted } }) catch continue;
            participant.subscribed.setPresent(kind, wanted);
        }
    }
    self.roster.has_screen_share = shares;
}

/// Somebody is on the SFU who is not in the call of the room.
pub fn hasStranger(self: *const RtcSession, now_ms: u64) bool {
    return for (self.participants.items) |participant| {
        if (participant.user_id == null and now_ms >= participant.seen_ms + stranger_grace_ms) break true;
    } else false;
}

/// Members who use another SFU, and so can neither hear nor be heard.
pub fn elsewhere(self: *const RtcSession) usize {
    const own = self.transport orelse return 0;
    var found: usize = 0;
    for (self.roster.entries.items) |entry| {
        if (entry.left or entry.member.transports.len == 0) continue;
        found += @intFromBool(!RtcDiscovery.isTrusted(own, entry.member.transports));
    }
    return found;
}

pub fn nextDeadline(self: *const RtcSession) ?u64 {
    var next: ?u64 = null;
    var stranger: ?u64 = null;
    for (self.participants.items) |participant| if (participant.user_id == null and !participant.is_reported) {
        stranger = @min(stranger orelse std.math.maxInt(u64), participant.seen_ms + stranger_grace_ms);
    };
    for ([_]?u64{
        self.machine.nextDeadline(),
        if (self.publishing == null) self.member.nextDeadline() else null,
        if (self.connecting == null) if (self.wants) |wants| wants.at else null else null,
        self.roster.nextExpiry(),
        stranger,
    }) |deadline| if (deadline) |at| {
        next = @min(next orelse at, at);
    };
    return next;
}

// What the user does

fn publish(self: *RtcSession, kind: TrackKind, enabled: bool) void {
    self.submit(.{ .set_enabled = .{ .session = self.media, .kind = kind, .enabled = enabled } }) catch {
        self.notice = .{ .permission_denied = kind };
        if (kind == .microphone) self.microphone = false else self.camera = false;
    };
}

fn setEnabled(self: *RtcSession, kind: TrackKind, enabled: bool) void {
    self.notice = null;
    if (kind == .microphone) self.microphone = enabled else self.camera = enabled;
    // Before that, it is only what the user wants.
    if (self.machine.state == .connected) self.publish(kind, enabled);
}

pub fn setMicrophone(self: *RtcSession, enabled: bool) void {
    self.setEnabled(.microphone, enabled);
}

pub fn setCamera(self: *RtcSession, enabled: bool) void {
    self.setEnabled(.camera, enabled);
}

pub fn setSharing(self: *RtcSession, enabled: bool) void {
    if (self.machine.state != .connected) return;
    self.notice = null;
    self.sharing = enabled;
    self.submit(if (enabled) .{ .start_share = .{ .session = self.media } } else .{ .stop_share = .{ .session = self.media } }) catch {
        self.notice = .{ .permission_denied = .screen };
        self.sharing = false;
    };
}

/// Shows the camera only to the user.
pub fn setPreview(self: *RtcSession, enabled: bool) void {
    if (enabled == self.preview or enabled and self.machine.state != .preview and self.machine.state != .failed) return;
    self.notice = null;
    self.preview_track = null;
    self.preview = enabled;
    self.submit(.{ .preview = .{ .enabled = enabled } }) catch {
        if (enabled) self.notice = .{ .permission_denied = .camera };
        self.preview = false;
    };
}

pub fn selectDevice(self: *RtcSession, kind: MediaEngine.DeviceKind, id: Text) void {
    for (self.devices.items) |device| if (device.kind == kind and std.mem.eql(u8, device.id, id)) {
        self.submit(.{ .select_device = .{ .kind = kind, .id = id } }) catch return;
        self.selected.put(kind, device.id);
    };
}

pub fn selectedDevice(self: *const RtcSession, kind: MediaEngine.DeviceKind) ?MediaEngine.Device {
    var fallback: ?MediaEngine.Device = null;
    for (self.devices.items) |device| if (device.kind == kind) {
        if (self.selected.get(kind)) |id| if (std.mem.eql(u8, id, device.id)) return device;
        if (fallback == null or device.is_default) fallback = device;
    };
    return fallback;
}

fn setDevices(self: *RtcSession, devices: []const MediaEngine.Device) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    var copies: std.ArrayList(MediaEngine.Device) = .empty;
    errdefer copies.deinit(self.allocator);
    var selected: std.EnumMap(MediaEngine.DeviceKind, []const u8) = .{};
    for (devices) |device| {
        const copy: MediaEngine.Device = .{ .kind = device.kind, .id = try arena.allocator().dupe(u8, device.id), .name = try arena.allocator().dupe(u8, device.name), .is_default = device.is_default };
        try copies.append(self.allocator, copy);
        if (self.selected.get(device.kind)) |id| if (std.mem.eql(u8, id, device.id)) selected.put(device.kind, copy.id);
    }
    self.devices.deinit(self.allocator);
    promoted(self.allocator, &self.device_arena).deinit();
    self.devices = copies;
    self.device_arena = arena.state;
    self.selected = selected;
}

/// What the grid shows now. Pictures of everything else are not sent any more. The engine learns of it with
/// the next `update`.
pub fn clearVisible(self: *RtcSession) void {
    for (self.participants.items) |*participant| participant.visible = .empty;
}
