const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const State = Inbox.Moderation.State;

/// Invites bob to the open room, removes the invite, bans and unbans, makes bob a moderator and
/// renames the room, and sees each change again through sync.
pub fn exercise(state: *desktop.State, tester: *ui.Tester) !void {
    const workspace = &state.workspace;
    var room_buf: [256]u8 = undefined;
    const room = try std.fmt.bufPrint(&room_buf, "{s}", .{workspace.selected orelse return error.MissingRoom});
    const me = state.session.?.user_id;
    var bob_buf: [256]u8 = undefined;
    const bob = try std.fmt.bufPrint(&bob_buf, "@bob{s}", .{me[std.mem.indexOfScalar(u8, me, ':') orelse return error.MissingServer ..]});
    workspace.moderation.open(&tester.ctx, bob);
    workspace.moderation.bans_open = true;

    try submit(state, .{ .invite_user = .{ .room_id = room, .user_id = bob } });
    try waitFor(state, tester, room, invited);
    try submit(state, .{ .kick_user = .{ .room_id = room, .user_id = bob, .reason = "probe" } });
    try waitFor(state, tester, room, notInvited);
    try submit(state, .{ .ban_user = .{ .room_id = room, .user_id = bob } });
    try waitFor(state, tester, room, banned);
    try submit(state, .{ .unban_user = .{ .room_id = room, .user_id = bob } });
    try waitFor(state, tester, room, notBanned);
    try submit(state, .{ .invite_user = .{ .room_id = room, .user_id = bob } });
    try waitFor(state, tester, room, invited);
    try submit(state, .{ .set_role = .{ .room_id = room, .user_id = bob, .role = .moderator } });
    try waitFor(state, tester, room, moderator);
    try submit(state, .{ .set_room_topic = .{ .room_id = room, .topic = "probe topic" } });
    try waitFor(state, tester, room, hasTopic);
    try submit(state, .{ .set_room_name = .{ .room_id = room, .name = "Probe renamed" } });
    try waitFor(state, tester, room, renamed);
    // The later checks of the probe look for the first name.
    try submit(state, .{ .set_room_name = .{ .room_id = room, .name = "Probe room" } });
    try waitFor(state, tester, room, restored);
}

fn invited(found: *const State) bool {
    return found.invited.len == 1;
}

fn notInvited(found: *const State) bool {
    return found.invited.len == 0;
}

fn banned(found: *const State) bool {
    return found.banned.len == 1;
}

fn notBanned(found: *const State) bool {
    return found.banned_count == 0;
}

fn moderator(found: *const State) bool {
    return if (found.member) |member| member.level == 50 else false;
}

fn hasTopic(found: *const State) bool {
    return std.mem.eql(u8, found.topic, "probe topic");
}

fn renamed(found: *const State) bool {
    return std.mem.eql(u8, found.name, "Probe renamed");
}

fn restored(found: *const State) bool {
    return std.mem.eql(u8, found.name, "Probe room");
}

fn submit(state: *desktop.State, request: Inbox.Action.Request) !void {
    _ = state.workspace.worker.submit(request) orelse return error.Refused;
}

fn waitFor(state: *desktop.State, tester: *ui.Tester, room: []const u8, done: *const fn (*const State) bool) !void {
    for (0..600) |_| {
        tester.settle(0.05);
        if (state.workspace.worker.hasFailed()) return error.SyncFailed;
        if (state.workspace.worker.rooms.moderation) |*found| {
            if (std.mem.eql(u8, found.room_id, room) and done(found)) return;
        }
        try std.Io.sleep(state.io, .fromMilliseconds(50), .awake);
    }
    return error.ModerationNotSynced;
}
