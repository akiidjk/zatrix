//! Where the rest of Zatrix meets the call rooms. `docs/rtc-rooms-integration.md` lists each line that calls
//! this from `Inbox.zig`, `Workspace.zig`, `Create.zig`, `Home.zig`, `SpaceOverview.zig` and `Controller.zig`.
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

/// Says what the state of a room allows. `own_level` is the power level of the user.
pub fn canTakePart(power_levels_content: ?std.json.Value, own_level: i64) bool {
    // Without the event everybody may send state.
    const content = power_levels_content orelse return true;
    if (content != .object) return false;
    const needed = level: {
        if (content.object.get("events")) |events| if (events == .object) if (events.object.get(contracts.names.legacy_member_type)) |level| break :level level;
        break :level content.object.get("state_default") orelse std.json.Value{ .integer = 50 };
    };
    return needed == .integer and own_level >= needed.integer;
}

// The worker

/// Makes the request of a task, on the thread of the worker. The result goes to `Host.complete`.
pub fn perform(io: std.Io, http: *matrix.HttpClient, allocator: std.mem.Allocator, session: *const matrix.auth.Session, policy: RtcDiscovery.Policy, task: *const RtcSession.Task) error{Canceled}!RtcSession.Result {
    return performTask(io, http, allocator, session, policy, task) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory, error.ConcurrencyUnavailable => .failed,
    };
}

fn performTask(io: std.Io, http: *matrix.HttpClient, allocator: std.mem.Allocator, session: *const matrix.auth.Session, policy: RtcDiscovery.Policy, task: *const RtcSession.Task) contracts.Error!RtcSession.Result {
    return switch (task.job) {
        .discover => .{ .discovered = try RtcDiscovery.discover(http, allocator, session, policy) },
        .authorize => |request| .{ .authorized = try RtcAuth.authorize(io, http, allocator, session, request) },
        .membership => |job| .{ .membership = try RtcMembership.perform(io, http, allocator, session, job.profile, job.op) },
    };
}

// Workspace.zig

/// The one call of the app and all of its views. The workspace owns it, from sign-in to sign-out.
pub const Host = struct {
    session: RtcSession,
    lobby: RtcLobby = .{},
    grid: RtcGrid = .{},
    pictures: RtcGrid.Pictures = .{},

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
            RtcLobby.note(c, sys, "rtc-busy", .warning, c.print("Leave the call in {s} first.", .{other}), .warning);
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

    pub fn complete(self: *Host, id: u64, result: RtcSession.Result, now_ms: u64) void {
        self.session.complete(id, result, now_ms);
    }

    /// Stops the media, forgets all tokens and cancels every timer.
    pub fn signOut(self: *Host, now_ms: u64) void {
        self.pictures.release();
        self.session.signOut(now_ms);
    }
};
