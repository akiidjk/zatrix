const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");

/// Sends a message to the plain room that is open, then sees one reply, edit, reaction and
/// redaction of it again through sync.
pub fn exercise(state: *desktop.State, tester: *ui.Tester) !void {
    const room = state.workspace.selected orelse return error.MissingRoom;
    _ = state.workspace.worker.enqueueText(room, "live original") orelse return error.Refused;
    const original = for (0..600) |_| {
        try step(state, tester);
        const found = find(state, "live original") orelse continue;
        if (found.delivery == .synced and found.event_id != null) break found;
    } else return error.MessageNotSynced;
    // The reader's copies go away with its next read.
    var event_buf: [256]u8 = undefined;
    var sender_buf: [256]u8 = undefined;
    var room_buf: [256]u8 = undefined;
    const event_id = try std.fmt.bufPrint(&event_buf, "{s}", .{original.event_id.?});
    const sender = try std.fmt.bufPrint(&sender_buf, "{s}", .{original.sender});
    const room_id = try std.fmt.bufPrint(&room_buf, "{s}", .{room});

    try send(state, room_id, .{ .reply = .{ .event_id = event_id, .sender = sender } }, "live reply");
    try send(state, room_id, .{ .edit = .{ .event_id = event_id, .msgtype = "m.text" } }, "live edit");
    try send(state, room_id, .{ .reaction = .{ .event_id = event_id, .key = "👍" } }, "");

    var reaction_buf: [256]u8 = undefined;
    const reaction = for (0..600) |_| {
        try step(state, tester);
        const edited = find(state, "live edit") orelse continue;
        const reply = find(state, "live reply") orelse continue;
        if (!edited.edited or reply.reply_to == null or edited.reactions.len != 1) continue;
        break try std.fmt.bufPrint(&reaction_buf, "{s}", .{edited.reactions[0].own_event_id orelse continue});
    } else return error.RelationsNotSynced;

    _ = state.workspace.worker.submit(.{ .redact_event = .{ .room_id = room_id, .event_id = reaction } }) orelse return error.Refused;
    for (0..600) |_| {
        try step(state, tester);
        const edited = find(state, "live edit") orelse continue;
        if (edited.reactions.len == 0) return;
    }
    return error.RedactionNotSynced;
}

fn send(state: *desktop.State, room_id: []const u8, kind: Inbox.Action.Relations.Kind, body: []const u8) !void {
    _ = state.workspace.worker.submit(.{ .send_relation = .{ .room_id = room_id, .kind = kind, .body = body } }) orelse return error.Refused;
}

fn step(state: *desktop.State, tester: *ui.Tester) !void {
    tester.settle(0.05);
    if (state.workspace.worker.hasFailed() or state.workspace.reader.failed) return error.SyncFailed;
    try std.Io.sleep(state.io, .fromMilliseconds(50), .awake);
}

fn find(state: *desktop.State, body: []const u8) ?Inbox.Message {
    for (state.workspace.reader.messages.items) |m| {
        if (std.mem.eql(u8, m.body, body)) return m;
    }
    return null;
}
