//! The small pictures under a message of those who read up to it.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const TimelineRows = @import("TimelineRows.zig");
const Text = []const u8;

const max_shown = 4;
const max_named = 20;
const side = 16;

/// The readers of each row, by its index, in the memory of `a`. Each is at the last row that they read, the
/// newest first.
/// One who read an event without a row, such as a vote, is at the row before it.
// ponytail: looks at every loaded message in every frame. Keep the result until a read or a receipt changes it if rooms with thousands of loaded messages lag.
pub fn place(a: std.mem.Allocator, rows: []const TimelineRows.Row, messages: []const Inbox.Message, receipts: Inbox.Receipts.Users, ignored: []const Text) error{OutOfMemory}!std.AutoHashMapUnmanaged(usize, []const Text) {
    var by_row: std.AutoHashMapUnmanaged(usize, []const Text) = .empty;
    if (receipts.count() == 0 or messages.len == 0) return by_row;
    var by_event: std.StringHashMapUnmanaged(std.ArrayList(Text)) = .empty;
    for (receipts.keys(), receipts.values()) |user, receipt| {
        if (Inbox.Ignored.has(ignored, user)) continue;
        const slot = try by_event.getOrPutValue(a, receipt.event_id, .empty);
        try slot.value_ptr.append(a, user);
    }
    var row: ?usize = null;
    var next: usize = 0;
    var readers: std.ArrayList(Text) = .empty;
    for (messages, 0..) |m, index| {
        while (next < rows.len and (rows[next].message == null or rows[next].message.? < index)) next += 1;
        if (next < rows.len and rows[next].message.? == index) {
            if (row) |at| if (readers.items.len > 0) try by_row.put(a, at, newest(readers.items, receipts));
            readers = .empty;
            row = next;
        }
        if (m.event_id) |id| if (by_event.get(id)) |users| try readers.appendSlice(a, users.items);
        for (m.covers) |id| if (by_event.get(id)) |users| try readers.appendSlice(a, users.items);
    }
    if (row) |at| if (readers.items.len > 0) try by_row.put(a, at, newest(readers.items, receipts));
    return by_row;
}

fn newest(users: []Text, receipts: Inbox.Receipts.Users) []const Text {
    std.mem.sort(Text, users, receipts, struct {
        fn isBefore(by: Inbox.Receipts.Users, x: Text, y: Text) bool {
            return by.get(x).?.ts > by.get(y).?.ts;
        }
    }.isBefore);
    return users;
}

pub fn view(c: *ui.Context, sys: design.System, avatars: *Avatars, members: []const Inbox.RoomMember, users: []const Text) void {
    const tk = sys.tokens;
    ui.key(c, "seen-by");
    const line = ui.div(c).row().wFull().pt(3).justifyEnd();
    defer line.end();
    const label = names(c, sys, members, users);
    const box = ui.div(c).row().itemsCenter().gap(2).tooltip(label, .{});
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .image, .label = label });
    for (users[0..@min(users.len, max_shown)]) |user| {
        ui.key(c, user);
        const picture = ui.div(c).size(side, side).rounded(side / 2).clip().bg(tk.surface_highest).border(tk.outline_variant).borderW(1).center();
        const name = Inbox.nameOf(members, user) orelse design.localpart(user);
        avatars.view(c, picture, user, @import("../Workspace.zig").initial(name), side, side / 2, 9);
        picture.end();
    }
    if (users.len > max_shown) ui.text(c, c.print("+{d}", .{users.len - max_shown}), .{ .size = 10, .weight = .medium, .color = tk.on_surface_variant });
}

fn names(c: *ui.Context, sys: design.System, members: []const Inbox.RoomMember, users: []const Text) Text {
    var out: std.ArrayList(u8) = .empty;
    const a = c.alloc();
    out.appendSlice(a, sys.t("Seen by ")) catch return sys.t("Seen");
    for (users[0..@min(users.len, max_named)], 0..) |user, index| {
        if (index > 0) out.appendSlice(a, ", ") catch return sys.t("Seen");
        out.appendSlice(a, design.clip(Inbox.nameOf(members, user) orelse design.localpart(user))) catch return sys.t("Seen");
    }
    if (users.len > max_named) out.print(a, "{s}", .{sys.fmt(c, " and {d} more", .{users.len - max_named})}) catch return sys.t("Seen");
    return out.items;
}

test "each reader is at the last row that they read, also past events without a row" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = [_]Inbox.Message{
        .{ .sender = "@a:x", .body = "1", .time = "", .event_id = "$1", .covers = &.{"$vote"} },
        // In a thread, so without a row.
        .{ .sender = "@a:x", .body = "2", .time = "", .event_id = "$2" },
        .{ .sender = "@a:x", .body = "3", .time = "", .event_id = "$3" },
    };
    const rows = [_]TimelineRows.Row{ .{}, .{ .message = 0 }, .{ .message = 2 } };
    var receipts: Inbox.Receipts.Users = .empty;
    for ([_][2]Text{ .{ "@b:x", "$vote" }, .{ "@c:x", "$2" }, .{ "@d:x", "$3" }, .{ "@e:x", "$gone" }, .{ "@f:x", "$3" } }) |entry| {
        try receipts.put(a, entry[0], .{ .event_id = try a.dupe(u8, entry[1]), .ts = 1 });
    }
    const placed = try place(a, &rows, &messages, receipts, &.{"@f:x"});
    try std.testing.expectEqual(2, placed.count());
    try std.testing.expectEqualDeep(@as([]const Text, &.{ "@b:x", "@c:x" }), placed.get(1).?);
    try std.testing.expectEqualDeep(@as([]const Text, &.{"@d:x"}), placed.get(2).?);
}
