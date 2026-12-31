//! Where the rest of Zatrix meets the call rooms.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const contracts = @import("RtcContracts.zig");
const Moderation = @import("../client/Moderation.zig");
const RtcAuth = @import("../client/RtcAuth.zig");
const RtcDiscovery = @import("../client/RtcDiscovery.zig");
const RtcKeys = @import("RtcKeys.zig");
const RtcMembership = @import("../client/RtcMembership.zig");
const RtcRoster = @import("RtcRoster.zig");
pub const RtcSession = @import("RtcSession.zig");
const RtcLobby = @import("../ui/RtcLobby.zig");
const RtcGrid = @import("../ui/RtcGrid.zig");
const RtcMiniBar = @import("../ui/RtcMiniBar.zig");
pub const RtcRoomBadge = @import("../ui/RtcRoomBadge.zig");
pub const RtcSummary = contracts.RtcSummary;
const rtc = contracts.rtc;
const Text = []const u8;
const gpa = std.heap.c_allocator;

// Create.zig

pub const CreateCallRoom = struct {
    name: Text,
    topic: ?Text = null,
    access: Moderation.Access,
    /// The Space that the room is made in.
    space_id: ?Text = null,
    user_id: Text,
    /// Opens the call for sticky memberships too. Older servers and clients do without.
    open_slot: bool = true,
};

/// The request for a room whose purpose is its call. It is not encrypted, as such a room could not have one
/// yet. `a` is an arena.
pub fn createRequest(a: std.mem.Allocator, room: CreateCallRoom) !matrix.rooms.CreateRequest {
    var state: std.ArrayList(Text) = .empty;
    if (room.space_id) |space| {
        const server = room.user_id[(std.mem.findScalar(u8, room.user_id, ':') orelse return error.InvalidUserId) + 1 ..];
        try state.append(a, try std.json.Stringify.valueAlloc(a, .{ .type = "m.space.parent", .state_key = space, .content = .{ .via = [_]Text{server}, .canonical = true } }, .{}));
        if (room.access == .spaces) try state.append(a, try std.fmt.allocPrint(a, "{{\"type\":\"m.room.join_rules\",\"state_key\":\"\",\"content\":{s}}}", .{try Moderation.accessContent(a, .spaces, &.{space})}));
    } else if (room.access == .spaces) return error.NoSpace;
    if (room.open_slot) try state.append(a, try std.json.Stringify.valueAlloc(a, .{ .type = contracts.names.slot_type, .state_key = contracts.names.room_slot, .content = .{ .status = "open", .application = .{ .type = contracts.names.application } } }, .{}));
    return .{
        .name = room.name,
        .topic = room.topic,
        .preset = if (room.access == .public) .public_chat else .private_chat,
        .creation_content = rtc.creation_content,
        .initial_state = state.items,
        .power_level_content_override = power_levels,
    };
}

/// Everybody may say that they are in the call, and nothing else that they could not in another room. An
/// override replaces all of `events`, so this repeats what the servers put there.
const power_levels =
    \\{"events":{"m.room.name":50,"m.room.avatar":50,"m.room.canonical_alias":50,"m.room.topic":50,"m.room.power_levels":100,"m.room.history_visibility":100,"m.room.server_acl":100,"m.room.encryption":100,"m.room.tombstone":100,"m.rtc.slot":100,"org.matrix.msc3401.call":50,"org.matrix.msc3401.call.member":0,"m.call.member":0,"m.rtc.member":0}}
;

// Inbox.zig, Home.zig and SpaceOverview.zig

/// `room_type` of the directory, of a hierarchy or of `m.room.create`.
pub fn isCallRoom(room_type: ?Text) bool {
    return std.mem.eql(u8, room_type orelse return false, rtc.room_type);
}

/// A room that the user is not in: servers do not tell who is in the call.
pub fn directorySummary() RtcSummary {
    return .{};
}

/// Reads one membership event, from the state or the timeline of a sync. False for any other event.
///
/// Pass a sticky event only if the server says that it still is one. All of them come with each sync, or
/// from the store, so a limited timeline misses nobody.
pub fn ingestEvent(roster: *RtcRoster, event: matrix.Event, now_ms: u64) std.mem.Allocator.Error!bool {
    var list = (rtc.parseMembership(roster.allocator, event) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Nobody can hear whoever wrote that, so they do not count. Their old state is gone too.
        error.InvalidRtc, error.UnsupportedEncryption => {
            if (event.state_key) |key| try roster.setState(key, &.{}, now_ms);
            return true;
        },
    }) orelse return false;
    defer list.deinit();
    if (event.state_key) |key| {
        const members = try roster.allocator.dupe(rtc.Membership, list.items);
        defer roster.allocator.free(members);
        var kept: std.ArrayList(rtc.Membership) = .initBuffer(members);
        for (list.items) |member| if (isRoomCall(member)) kept.appendAssumeCapacity(member);
        try roster.setState(key, kept.items, now_ms);
        return true;
    }
    const sticky = stickyOf(event) orelse return true;
    for (list.items) |member| {
        if (!isRoomCall(member)) continue;
        var copy = member;
        copy.expires_ms = sticky;
        try roster.ingest(copy, now_ms);
    }
    if (list.items.len == 0) {
        const member = event.raw.object.get("content").?.object.get("member").?;
        roster.leave(event.sender.?.bytes, member.object.get("id").?.string, @min(numberOf(event.raw, "origin_server_ts") orelse 0, now_ms) +| sticky);
    }
    return true;
}

fn stickyOf(event: matrix.Event) ?u64 {
    const sticky = event.raw.object.get("sticky") orelse event.raw.object.get("msc4354_sticky") orelse return null;
    return @min(numberOf(sticky, "duration_ms") orelse return null, std.time.ms_per_hour);
}

fn numberOf(value: std.json.Value, name: Text) ?u64 {
    if (value != .object) return null;
    return switch (value.object.get(name) orelse return null) {
        .integer => |n| std.math.cast(u64, n),
        .number_string => |digits| std.fmt.parseUnsigned(u64, digits, 10) catch null,
        else => null,
    };
}

fn isRoomCall(member: rtc.Membership) bool {
    return std.mem.eql(u8, member.slot_id, contracts.names.room_slot);
}

/// Whether the state of the room lets this device say that it is in the call. Where that is not known, the
/// server decides.
pub fn canTakePart(room: *const matrix.SyncStore.Room, user_id: Text, device_id: Text) std.mem.Allocator.Error!bool {
    const own = matrix.UserId.parseHistorical(user_id) catch return false;
    const key = rtc.legacyStateKeyAlloc(gpa, user_id, device_id, "") catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidRtc => return false,
    };
    defer gpa.free(key);
    return try matrix.permissions.check(gpa, room, own, own, .{ .send_state = .{ .event_type = contracts.names.legacy_member_type, .state_key = key } }) != .denied;
}

/// What a sync knows about a call room.
pub const CallState = struct {
    can_take_part: bool = true,
    /// Null without one, and closed if it makes no sense.
    slot: ?rtc.Slot = null,
    /// The events that say who is in the call.
    members: []const Text = &.{},
    /// When the time of the next one of them is over.
    ends_ms: ?u64 = null,
};

/// Everybody can write memberships, and the roster has an end too.
const max_member_events = 1024;

/// `a` is an arena.
pub fn readState(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, user_id: Text, device_id: Text, now_ms: u64) std.mem.Allocator.Error!struct { CallState, RtcSummary } {
    var members: std.ArrayList(Text) = .empty;
    for (room.state.keys(), room.state.values()) |key, event| {
        if (!std.mem.eql(u8, key.event_type, contracts.names.legacy_member_type) and !std.mem.eql(u8, key.event_type, "m.call.member")) continue;
        if (members.items.len < max_member_events) try members.append(a, try a.dupe(u8, event.bytes));
    }
    // Their timeline is part of these.
    for (room.sticky.items) |sticky| {
        if (sticky.isActive(now_ms) and members.items.len < max_member_events) try members.append(a, try a.dupe(u8, sticky.event.bytes));
    }
    var roster = try rosterOf(gpa, members.items, now_ms);
    defer roster.deinit();
    return .{ .{
        .can_take_part = try canTakePart(room, user_id, device_id),
        .slot = try slotOf(a, room),
        .members = members.items,
        .ends_ms = roster.nextExpiry(),
    }, roster.summary() };
}

fn slotOf(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) std.mem.Allocator.Error!?rtc.Slot {
    const raw = room.stateEvent(contracts.names.slot_type, contracts.names.room_slot) orelse
        room.stateEvent("org.matrix.msc4143.rtc.slot", contracts.names.room_slot) orelse return null;
    const closed: rtc.Slot = .{ .id = contracts.names.room_slot };
    // It borrows the event.
    const doc = parseEvent(a, raw.bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else closed;
    return rtc.parseSlot(doc) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else closed;
}

fn parseEvent(a: std.mem.Allocator, bytes: Text) !matrix.Event {
    return .fromValue((try matrix.parseJson(a, bytes)).value);
}

/// Who is in a call by these events. For whoever is not named, nobody is there.
pub fn rosterOf(allocator: std.mem.Allocator, members: []const Text, now_ms: u64) std.mem.Allocator.Error!RtcRoster {
    var roster: RtcRoster = .init(allocator);
    errdefer roster.deinit();
    roster.known = true;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (members) |bytes| {
        defer _ = arena.reset(.retain_capacity);
        const event = parseEvent(arena.allocator(), bytes) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        _ = try ingestEvent(&roster, event, now_ms);
    }
    _ = roster.expire(now_ms);
    return roster;
}

// The worker

/// Makes the request of a task, on the thread of the worker. The result goes to `Host.complete`.
pub fn perform(io: std.Io, http: *matrix.HttpClient, allocator: std.mem.Allocator, session: *const matrix.auth.Session, policy: RtcDiscovery.Policy, job: RtcSession.Task.Job) error{Canceled}!RtcSession.Result {
    return performJob(io, http, allocator, session, policy, job) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory, error.ConcurrencyUnavailable => .failed,
    };
}

fn performJob(io: std.Io, http: *matrix.HttpClient, allocator: std.mem.Allocator, session: *const matrix.auth.Session, policy: RtcDiscovery.Policy, job: RtcSession.Task.Job) contracts.Error!RtcSession.Result {
    return switch (job) {
        .discover => .{ .discovered = try RtcDiscovery.discover(http, allocator, session, policy) },
        .authorize => |request| .{ .authorized = try RtcAuth.authorize(io, http, allocator, session, request) },
        .membership => |member| .{ .membership = try RtcMembership.perform(io, http, allocator, session, member.profile, member.op) },
    };
}

// Workspace.zig

/// The one call of the app and all of its views. The workspace owns it, from sign-in to sign-out.
pub const Host = struct {
    session: RtcSession,
    lobby: RtcLobby = .{},
    grid: RtcGrid = .{},
    pictures: RtcGrid.Pictures = .{},
    /// Overflow menu anchor for the compact sidebar call dock.
    dock_menu: ?ui.Rect = null,

    /// `engine` is null if this build has none. `user_id` and `device_id` are borrowed.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, engine: ?contracts.MediaEngine, user_id: Text, device_id: Text) Host {
        return .{ .session = .init(allocator, io, engine, user_id, device_id) };
    }

    /// Before the engine shuts down, as it wants all of its pictures back.
    pub fn deinit(self: *Host) void {
        self.pictures.deinit();
        self.session.deinit();
        self.* = undefined;
    }

    /// At the start of each frame.
    pub fn update(self: *Host, now_ms: u64) void {
        self.pictures.begin();
        self.session.update(now_ms);
        if (self.session.media == 0 and !self.session.preview) self.pictures.release();
    }

    /// In place of the timeline of a call room. Opens its lobby, unless another call runs. True once the user
    /// cancels, which wants the messages of the room instead.
    pub fn viewRoom(self: *Host, c: *ui.Context, sys: design.System, room: RtcSession.Room, avatars: ?*@import("../ui/Avatars.zig"), now_ms: u64) bool {
        if (!self.session.isIn(room.id)) self.session.open(room, now_ms) catch {
            const box = ui.div(c).column().wFull().grow().center().p(16);
            defer box.end();
            const other = if (self.session.room) |other| other.name else "";
            RtcLobby.note(c, sys, "rtc-busy", .warning, sys.fmt(c, "Leave the call in {s} first.", .{other}), .warning);
            return false;
        };
        switch (self.session.machine.state) {
            .connected, .reconnecting => self.grid.view(c, sys, &self.session, &self.pictures, avatars, now_ms),
            else => return self.lobby.view(c, sys, &self.session, &self.pictures, now_ms),
        }
        return false;
    }

    /// Another room or page is shown now. A lobby that nobody looks at is closed, and a call goes on.
    pub fn leaveRoom(self: *Host, now_ms: u64) void {
        if (self.session.isActive() or self.session.machine.state == .leaving) {
            // No picture of it is on the screen.
            self.session.clearVisible();
        } else self.session.cancel(now_ms);
    }

    /// The call while something else is shown. Draw it before the dialogs. Returns the room to go to.
    pub fn viewBar(self: *Host, c: *ui.Context, sys: design.System, shown_room: ?Text, top: f32, now_ms: u64) ?Text {
        if (!self.session.isActive()) return null;
        const id = self.session.room.?.id;
        if (shown_room) |shown| if (std.mem.eql(u8, shown, id)) return null;
        switch (RtcMiniBar.view(c, sys, &self.session, top) orelse return null) {
            .return_to_call => return id,
            .leave => self.session.leave(now_ms),
        }
        return null;
    }

    /// The call controls docked in the sidebar right above the user bar. Returns the room to go to.
    pub fn viewDock(self: *Host, c: *ui.Context, sys: design.System, width: f32, now_ms: u64) ?Text {
        if (!self.session.isActive()) {
            self.dock_menu = null;
            return null;
        }
        const id = self.session.room.?.id;
        switch (RtcMiniBar.dock(c, sys, &self.session, &self.dock_menu, width) orelse return null) {
            .return_to_call => return id,
            .leave => self.session.leave(now_ms),
        }
        return null;
    }

    /// Opens the lobby of a room, unless another call runs. `state` is what the sync knows about it.
    pub fn openRoom(self: *Host, room: RtcSession.Room, state: CallState, now_ms: u64) void {
        if (self.session.isIn(room.id)) return;
        self.session.open(room, now_ms) catch return;
        self.readMembers(state.members, now_ms) catch {};
    }

    /// The rooms were synced. Null if the user is not in the room of the call any more.
    pub fn roomSynced(self: *Host, room: ?RtcSession.Room, state: CallState, now_ms: u64) void {
        var next = room orelse self.session.room orelse return;
        next.in_room = room != null;
        if (room != null) self.readMembers(state.members, now_ms) catch {};
        // Without memory nobody can say that the call is still allowed.
        self.session.roomChanged(next, now_ms) catch self.session.leave(now_ms);
    }

    /// Keeps what the session itself put into its roster.
    fn readMembers(self: *Host, members: []const Text, now_ms: u64) !void {
        const old = &self.session.roster;
        var fresh = try rosterOf(self.session.allocator, members, now_ms);
        fresh.has_screen_share = old.has_screen_share;
        fresh.own = old.own;
        old.own = null;
        old.deinit();
        old.* = fresh;
    }

    pub fn complete(self: *Host, id: u64, result: RtcSession.Result, now_ms: u64) void {
        self.session.complete(id, result, now_ms);
    }

    /// Stops the media, forgets all tokens and cancels every timer.
    pub fn signOut(self: *Host, now_ms: u64) void {
        self.pictures.release();
        self.session.signOut(now_ms);
    }
};
