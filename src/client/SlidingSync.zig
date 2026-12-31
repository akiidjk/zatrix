//! Simplified Sliding Sync (MSC4186) state, progressive windowing, room subscriptions, and
//! homeserver capability probing for `Inbox.Worker`.
const std = @import("std");
const matrix = @import("matrix");
const ss = matrix.sliding_sync;
const Session = matrix.auth.Session;
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const conn_id = "zatrix";
/// Initial inclusive window end (30 most recent rooms) for fast startup on large accounts.
pub const initial_room_window: u64 = 29;
/// Upper cap on the progressive room window; rooms beyond it stay accessible via `room_subscriptions`.
pub const max_room_window: u64 = 999;

pub const Mode = enum { unknown, enabled, unsupported };

pub const space_state = [_]ss.StateEntry{
    .{ .event_type = "m.room.create", .state_key = "" },
    .{ .event_type = "m.room.name", .state_key = "" },
    .{ .event_type = "m.room.avatar", .state_key = "" },
    .{ .event_type = "m.room.topic", .state_key = "" },
    .{ .event_type = "m.room.canonical_alias", .state_key = "" },
    .{ .event_type = "m.room.member", .state_key = "$ME" },
    .{ .event_type = "m.room.power_levels", .state_key = "" },
    .{ .event_type = "m.space.child", .state_key = "*" },
    .{ .event_type = "in.cinny.room.power_level_tags", .state_key = "" },
    .{ .event_type = "m.room.image_pack", .state_key = "*" },
    .{ .event_type = "im.ponies.room_emotes", .state_key = "*" },
};

pub const invite_state = [_]ss.StateEntry{
    .{ .event_type = "m.room.member", .state_key = "$ME" },
};

pub const room_state = [_]ss.StateEntry{
    .{ .event_type = "m.room.create", .state_key = "" },
    .{ .event_type = "m.room.name", .state_key = "" },
    .{ .event_type = "m.room.avatar", .state_key = "" },
    .{ .event_type = "m.room.topic", .state_key = "" },
    .{ .event_type = "m.room.canonical_alias", .state_key = "" },
    .{ .event_type = "m.room.encryption", .state_key = "" },
    .{ .event_type = "m.room.tombstone", .state_key = "" },
    .{ .event_type = "m.room.power_levels", .state_key = "" },
    .{ .event_type = "m.room.join_rules", .state_key = "" },
    .{ .event_type = "m.room.history_visibility", .state_key = "" },
    .{ .event_type = "m.room.guest_access", .state_key = "" },
    .{ .event_type = "m.room.pinned_events", .state_key = "" },
    .{ .event_type = "m.room.member", .state_key = "$ME" },
    .{ .event_type = "m.room.member", .state_key = "$LAZY" },
    .{ .event_type = "m.space.parent", .state_key = "*" },
    .{ .event_type = "in.cinny.room.power_level_tags", .state_key = "" },
    .{ .event_type = "m.room.image_pack", .state_key = "*" },
    .{ .event_type = "im.ponies.room_emotes", .state_key = "*" },
    .{ .event_type = "org.matrix.msc3401.call.member", .state_key = "*" },
    .{ .event_type = "m.rtc.member", .state_key = "*" },
};

pub const subscription_state = [_]ss.StateEntry{
    .{ .event_type = "*", .state_key = "*" },
};

pub const default_extensions: ss.ExtensionsRequest = .{
    .to_device = .{ .enabled = true, .limit = 100 },
    .e2ee = .{ .enabled = true },
    .account_data = .{ .enabled = true, .lists = &.{"*"}, .rooms = &.{"*"} },
    .typing = .{ .enabled = true, .lists = &.{"*"}, .rooms = &.{"*"} },
    .receipts = .{ .enabled = true, .lists = &.{"*"}, .rooms = &.{"*"} },
    .presence = .{ .enabled = true },
};

const space_types = [_]?Text{"m.space"};

pub const State = struct {
    mode: Mode = .unknown,
    rooms_end: u64 = initial_room_window,
    rooms_total: ?u64 = null,
    active_room: ?[]u8 = null,
    subscription_dirty: bool = false,

    pub fn deinit(self: *State) void {
        if (self.active_room) |room| gpa.free(room);
        self.* = .{};
    }

    pub fn resetWindow(self: *State) void {
        self.rooms_end = initial_room_window;
        self.rooms_total = null;
    }

    /// Updates the explicitly subscribed room (open timeline or settings modal). Marks the
    /// subscription dirty so an idle sliding long-poll is interrupted to fetch full state at once.
    pub fn setActiveRoom(self: *State, room_id: ?Text) void {
        const current = self.active_room orelse "";
        const next = room_id orelse "";
        if (std.mem.eql(u8, current, next)) return;
        const copy: ?[]u8 = if (room_id) |id| gpa.dupe(u8, id) catch return else null;
        if (self.active_room) |old| gpa.free(old);
        self.active_room = copy;
        if (self.mode == .enabled and copy != null) self.subscription_dirty = true;
    }

    /// True while the room list still has more rooms on the server than our current window.
    pub fn isExpanding(self: State) bool {
        const total = self.rooms_total orelse return false;
        return total > self.rooms_end + 1 and self.rooms_end < max_room_window;
    }

    /// Advances the sliding room window after a sync reports `total_rooms`.
    pub fn advanceWindow(self: *State, total_rooms: ?u64) void {
        if (total_rooms) |total| self.rooms_total = total;
        const total = self.rooms_total orelse return;
        if (total <= self.rooms_end + 1 or self.rooms_end >= max_room_window) return;
        const steps = [_]u64{ 99, 249, 499, max_room_window };
        const next_step = for (steps) |step| {
            if (step > self.rooms_end) break step;
        } else max_room_window;
        self.rooms_end = @min(next_step, @min(total - 1, max_room_window));
    }
};

/// Checks `/_matrix/client/versions` for `org.matrix.simplified_msc3575`. Any failure or absent
/// feature returns `.unsupported` so callers fall back cleanly to `/v3/sync`.
pub fn probe(http: *matrix.HttpClient, session: *const Session) Mode {
    var outcome = matrix.discovery.validateHomeserver(http, gpa, session.base_url, .{
        .scheme_policy = session.scheme_policy,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch return .unsupported;
    defer outcome.deinit(gpa);
    return switch (outcome) {
        .valid => |hs| if (hs.versions.supportsSlidingSync()) .enabled else .unsupported,
        .failed => .unsupported,
    };
}

pub fn buildLists(rooms_end: u64, room_range: *[1]ss.Range) [3]ss.List {
    room_range.* = .{.{ 0, rooms_end }};
    return .{
        .{
            .name = "spaces",
            .ranges = &.{.{ 0, 99 }},
            .required_state = &space_state,
            .timeline_limit = 0,
            .filters = .{ .room_types = &space_types, .is_invite = false },
        },
        .{
            .name = "invites",
            .ranges = &.{.{ 0, 49 }},
            .required_state = &invite_state,
            .timeline_limit = 0,
            .filters = .{ .is_invite = true },
        },
        .{
            .name = "rooms",
            .ranges = room_range,
            .required_state = &room_state,
            .timeline_limit = 20,
            .include_heroes = true,
            .filters = .{ .not_room_types = &space_types, .is_invite = false },
        },
    };
}

pub fn buildSubscription(room_id: Text) ss.RoomSubscription {
    return .{
        .room_id = room_id,
        .required_state = &subscription_state,
        .timeline_limit = 50,
        .include_heroes = true,
    };
}

test "progressive window expands cleanly in bounded steps and resets" {
    var st: State = .{ .mode = .enabled };
    defer st.deinit();
    try std.testing.expectEqual(initial_room_window, st.rooms_end);
    try std.testing.expect(!st.isExpanding());

    st.advanceWindow(120);
    try std.testing.expectEqual(@as(u64, 99), st.rooms_end);
    try std.testing.expect(st.isExpanding());

    st.advanceWindow(120);
    try std.testing.expectEqual(@as(u64, 119), st.rooms_end);
    try std.testing.expect(!st.isExpanding());

    st.resetWindow();
    try std.testing.expectEqual(initial_room_window, st.rooms_end);
    try std.testing.expectEqual(@as(?u64, null), st.rooms_total);
}
