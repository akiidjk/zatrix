//! Simplified Sliding Sync (MSC4186) state, progressive windowing, room subscriptions, and
//! homeserver capability probing for `Inbox.Worker`.
//!
//! Ownership contract: `State` is owned exclusively by the UI thread (`Inbox.Worker.pollWork`,
//! `applyWorkResult`, `applySyncPollResult`, `setSubscribedRoom`, `retry`). Background jobs
//! receive value snapshots (`Windows`, duplicated room ID) and return `ProbeResult` / `ListTotals`
//! / `LiveRoom` back to the UI thread.
//!
//! Inventory contract: rooms left voluntarily on another device while disconnected are not
//! inferred from absence in a partial window; full reconciliation requires complete list coverage
//! or explicit leave/membership updates.
const std = @import("std");
const matrix = @import("matrix");
const ss = matrix.sliding_sync;
const Session = matrix.auth.Session;
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const conn_id = "zatrix";
/// Initial inclusive window ends for fast startup on large accounts.
pub const initial_room_window: u64 = 29;
pub const max_room_window: u64 = 4999;
pub const initial_space_window: u64 = 99;
pub const max_space_window: u64 = 999;
pub const initial_invite_window: u64 = 49;
pub const max_invite_window: u64 = 499;
/// Backoff before re-probing `/_matrix/client/versions` after a transient failure.
pub const probe_retry_delay_ms: i64 = 60_000;

pub const Mode = enum { unknown, enabled, unsupported, retry_probe };
pub const ProbeResult = enum { enabled, unsupported, transient_error };

pub const Windows = struct {
    rooms_end: u64 = initial_room_window,
    spaces_end: u64 = initial_space_window,
    invites_end: u64 = initial_invite_window,
};

pub const ListTotals = struct {
    rooms: ?u64 = null,
    spaces: ?u64 = null,
    invites: ?u64 = null,
};

/// Per-room live-event metadata preserved from `SlidingUpdate.rooms` so historical timeline
/// events delivered during progressive window expansion do not trigger notifications or call rings.
pub const LiveRoom = struct {
    room_id: []u8,
    num_live: ?u64 = null,
    initial: bool = false,
};

pub fn freeLiveRooms(rooms: []LiveRoom) void {
    for (rooms) |r| gpa.free(r.room_id);
    if (rooms.len > 0) gpa.free(rooms);
}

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

/// Synapse's MSC4186 endpoint has no `presence` extension and ignores `set_presence`, so presence
/// is omitted here (explicit `PUT`/`GET /presence/{userId}/status` remain available).
pub const default_extensions: ss.ExtensionsRequest = .{
    .to_device = .{ .enabled = true, .limit = 100 },
    .e2ee = .{ .enabled = true },
    .account_data = .{ .enabled = true, .lists = &.{"*"}, .rooms = &.{"*"} },
    .typing = .{ .enabled = true, .lists = &.{"*"}, .rooms = &.{"*"} },
    .receipts = .{ .enabled = true, .lists = &.{"*"}, .rooms = &.{"*"} },
};

const space_types = [_]?Text{"m.space"};

pub const State = struct {
    mode: Mode = .unknown,
    probe_retry_at: ?std.Io.Timestamp = null,
    windows: Windows = .{},
    rooms_total: ?u64 = null,
    spaces_total: ?u64 = null,
    invites_total: ?u64 = null,
    active_room: ?[]u8 = null,
    subscription_dirty: bool = false,
    /// Allows at most one immediate recovery after `M_UNKNOWN_POS` before entering offline backoff.
    unknown_pos_retried: bool = false,

    pub fn deinit(self: *State) void {
        if (self.active_room) |room| gpa.free(room);
        self.* = .{};
    }

    pub fn resetWindow(self: *State) void {
        self.windows = .{};
        self.rooms_total = null;
        self.spaces_total = null;
        self.invites_total = null;
    }

    /// True when discovery should run on the next online work step.
    pub fn needsProbe(self: State, io: std.Io) bool {
        return switch (self.mode) {
            .unknown => true,
            .retry_probe => blk: {
                const at = self.probe_retry_at orelse break :blk true;
                break :blk std.Io.Timestamp.now(io, .awake).nanoseconds >= at.nanoseconds;
            },
            .enabled, .unsupported => false,
        };
    }

    /// Applies a capability probe outcome on the UI thread.
    pub fn applyProbe(self: *State, result: ProbeResult, io: std.Io) void {
        switch (result) {
            .enabled => {
                self.mode = .enabled;
                self.probe_retry_at = null;
            },
            .unsupported => {
                self.mode = .unsupported;
                self.probe_retry_at = null;
            },
            .transient_error => {
                self.mode = .retry_probe;
                self.probe_retry_at = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(probe_retry_delay_ms));
            },
        }
    }

    /// Re-arms discovery immediately after reconnect or manual retry if the previous probe had a
    /// transient failure.
    pub fn retryProbe(self: *State) void {
        if (self.mode == .retry_probe) self.probe_retry_at = null;
    }

    /// Updates the explicitly subscribed room (open timeline or settings modal). Marks the
    /// subscription dirty on any actual selection change, including clearing selection, so an idle
    /// sliding long-poll is interrupted promptly.
    pub fn setActiveRoom(self: *State, room_id: ?Text) void {
        const current = self.active_room orelse "";
        const next = room_id orelse "";
        if (std.mem.eql(u8, current, next)) return;
        const copy: ?[]u8 = if (room_id) |id| gpa.dupe(u8, id) catch return else null;
        if (self.active_room) |old| gpa.free(old);
        self.active_room = copy;
        self.subscription_dirty = true;
    }

    /// True while any list still has more rooms on the server than our current window.
    pub fn isExpanding(self: State) bool {
        return needsMore(self.windows.rooms_end, self.rooms_total, max_room_window) or
            needsMore(self.windows.spaces_end, self.spaces_total, max_space_window) or
            needsMore(self.windows.invites_end, self.invites_total, max_invite_window);
    }

    /// Advances the sliding list windows after a sync reports list totals.
    pub fn advanceWindow(self: *State, totals: ListTotals) void {
        if (totals.rooms) |total| self.rooms_total = total;
        if (totals.spaces) |total| self.spaces_total = total;
        if (totals.invites) |total| self.invites_total = total;
        self.windows.rooms_end = stepWindow(self.windows.rooms_end, self.rooms_total, max_room_window, &.{ 99, 249, 499, 999, 1999, max_room_window });
        self.windows.spaces_end = stepWindow(self.windows.spaces_end, self.spaces_total, max_space_window, &.{ 249, 499, max_space_window });
        self.windows.invites_end = stepWindow(self.windows.invites_end, self.invites_total, max_invite_window, &.{ 149, 299, max_invite_window });
    }
};

fn needsMore(current_end: u64, total_opt: ?u64, max_end: u64) bool {
    const total = total_opt orelse return false;
    return total > current_end + 1 and current_end < max_end;
}

fn stepWindow(current_end: u64, total_opt: ?u64, max_end: u64, steps: []const u64) u64 {
    const total = total_opt orelse return current_end;
    if (total <= current_end + 1 or current_end >= max_end) return current_end;
    const next_step = for (steps) |step| {
        if (step > current_end) break step;
    } else max_end;
    return @min(next_step, @min(total - 1, max_end));
}

/// Checks `/_matrix/client/versions` for `org.matrix.simplified_msc3575`. Distinguishes confirmed
/// absence (`.unsupported`) from temporary network or 5xx/429 failures (`.transient_error`).
pub fn probe(http: *matrix.HttpClient, session: *const Session) ProbeResult {
    var outcome = matrix.discovery.validateHomeserver(http, gpa, session.base_url, .{
        .scheme_policy = session.scheme_policy,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch return .transient_error;
    defer outcome.deinit(gpa);
    return switch (outcome) {
        .valid => |hs| if (hs.versions.supportsSlidingSync()) .enabled else .unsupported,
        .failed => |reason| switch (reason) {
            .transport => .transient_error,
            .http_status => |status| if (status.status >= 500 or status.status == 429) .transient_error else .unsupported,
            .invalid_base_url, .insecure_base_url, .response_too_large, .invalid_response => .unsupported,
        },
    };
}

pub fn buildLists(windows: Windows, ranges_buf: *[3][1]ss.Range) [3]ss.List {
    ranges_buf.* = .{
        .{.{ 0, windows.spaces_end }},
        .{.{ 0, windows.invites_end }},
        .{.{ 0, windows.rooms_end }},
    };
    return .{
        .{
            .name = "spaces",
            .ranges = &ranges_buf[0],
            .required_state = &space_state,
            .timeline_limit = 0,
            .filters = .{ .room_types = &space_types, .is_invite = false },
        },
        .{
            .name = "invites",
            .ranges = &ranges_buf[1],
            .required_state = &invite_state,
            .timeline_limit = 0,
            .filters = .{ .is_invite = true },
        },
        .{
            .name = "rooms",
            .ranges = &ranges_buf[2],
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

/// Computes the trailing live slice length for a room timeline given its MSC4186 metadata.
pub fn liveSuffixLen(timeline_len: usize, live_rooms: []const LiveRoom, room_id: Text) usize {
    for (live_rooms) |meta| {
        if (!std.mem.eql(u8, meta.room_id, room_id)) continue;
        if (meta.num_live) |n| return @min(@as(usize, @intCast(@min(n, std.math.maxInt(usize)))), timeline_len);
        return if (meta.initial) 0 else timeline_len;
    }
    return timeline_len;
}

test "progressive windows expand cleanly in bounded steps and reset" {
    var st: State = .{ .mode = .enabled };
    defer st.deinit();
    try std.testing.expectEqual(initial_room_window, st.windows.rooms_end);
    try std.testing.expectEqual(initial_space_window, st.windows.spaces_end);
    try std.testing.expectEqual(initial_invite_window, st.windows.invites_end);
    try std.testing.expect(!st.isExpanding());

    st.advanceWindow(.{ .rooms = 120, .spaces = 150, .invites = 60 });
    try std.testing.expectEqual(@as(u64, 99), st.windows.rooms_end);
    try std.testing.expectEqual(@as(u64, 149), st.windows.spaces_end);
    try std.testing.expectEqual(@as(u64, 59), st.windows.invites_end);
    try std.testing.expect(st.isExpanding());

    st.advanceWindow(.{ .rooms = 120, .spaces = 150, .invites = 60 });
    try std.testing.expectEqual(@as(u64, 119), st.windows.rooms_end);
    try std.testing.expect(!st.isExpanding());

    st.setActiveRoom("!a:matrix.test");
    try std.testing.expect(st.subscription_dirty);
    st.subscription_dirty = false;
    st.setActiveRoom(null);
    try std.testing.expect(st.subscription_dirty);

    st.resetWindow();
    try std.testing.expectEqual(initial_room_window, st.windows.rooms_end);
    try std.testing.expectEqual(@as(?u64, null), st.rooms_total);
}

test "liveSuffixLen restricts historical timelines on initial and expanded sliding responses" {
    const r1 = try gpa.dupe(u8, "!r1:matrix.test");
    defer gpa.free(r1);
    const r2 = try gpa.dupe(u8, "!r2:matrix.test");
    defer gpa.free(r2);
    const r3 = try gpa.dupe(u8, "!r3:matrix.test");
    defer gpa.free(r3);
    const meta = [_]LiveRoom{
        .{ .room_id = r1, .num_live = 0, .initial = true },
        .{ .room_id = r2, .num_live = 1, .initial = false },
        .{ .room_id = r3, .num_live = null, .initial = true },
    };
    try std.testing.expectEqual(@as(usize, 0), liveSuffixLen(5, &meta, "!r1:matrix.test"));
    try std.testing.expectEqual(@as(usize, 1), liveSuffixLen(5, &meta, "!r2:matrix.test"));
    try std.testing.expectEqual(@as(usize, 0), liveSuffixLen(5, &meta, "!r3:matrix.test"));
    try std.testing.expectEqual(@as(usize, 5), liveSuffixLen(5, &meta, "!other:matrix.test"));
}
