//! The rooms that were open last, in a bar above the room list. They are only in memory, and gone with
//! the session.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const Workspace = @import("../Workspace.zig");
const Breadcrumbs = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// As many as fit in one line of the narrowest room list.
pub const max = 8;
const side = 28;

/// The latest first, each once.
ids: std.ArrayList([]u8) = .empty,

pub fn deinit(self: *Breadcrumbs) void {
    for (self.ids.items) |id| gpa.free(id);
    self.ids.deinit(gpa);
    self.* = .{};
}

/// Notes the room that is open now.
pub fn record(self: *Breadcrumbs, id: Text) void {
    const at = for (self.ids.items, 0..) |known, index| {
        if (std.mem.eql(u8, known, id)) break index;
    } else null;
    if (at) |index| return std.mem.rotate([]u8, self.ids.items[0 .. index + 1], index);
    self.ids.ensureTotalCapacity(gpa, max) catch return;
    const copy = gpa.dupe(u8, id) catch return;
    if (self.ids.items.len == max) gpa.free(self.ids.pop().?);
    self.ids.insertAssumeCapacity(0, copy);
}

/// Forgets rooms that were left, and chats with ignored users.
pub fn prune(self: *Breadcrumbs, rooms: []const Inbox.Room, ignored: []const Text) void {
    var index = self.ids.items.len;
    while (index > 0) {
        index -= 1;
        const room = find(rooms, self.ids.items[index]);
        if (room) |known| if (!Inbox.Ignored.has(ignored, known.direct_user orelse "")) continue;
        gpa.free(self.ids.orderedRemove(index));
    }
}

fn find(rooms: []const Inbox.Room, id: Text) ?Inbox.Room {
    for (rooms) |room| if (std.mem.eql(u8, room.id, id)) return room;
    return null;
}

/// Returns the room that was clicked. One room alone is nothing to go back to.
pub fn view(self: *const Breadcrumbs, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, selected: Text, avatars: *Avatars) ?Text {
    if (self.ids.items.len < 2) return null;
    const tk = sys.tokens;
    var clicked: ?Text = null;
    ui.key(c, "breadcrumbs");
    {
        const bar = ui.div(c).row().wFull().px(8).py(6).gap(2).itemsCenter();
        defer bar.end();
        for (self.ids.items) |id| {
            const room = find(rooms, id) orelse continue;
            const is_current = std.mem.eql(u8, id, selected);
            const title = design.clip(room.title);
            ui.key(c, c.print("crumb:{s}", .{id}));
            const chip = ui.div(c).size(side, side).rounded(sys.radius).bg(if (is_current) tk.surface_highest else tk.surface_high)
                .border(if (is_current) sys.theme.accent else tk.outline_variant).borderW(if (is_current) 2 else 1)
                .center().hover(tk.surface_highest).control().tooltip(title, .{});
            defer chip.end();
            ui.access.describe(c, chip.index, .{
                .role = .button,
                .label = sys.fmt(c, "Go to {s}{s}", .{ title, if (room.highlight_count > 0) sys.t(", mentioned") else if (room.isUnread()) sys.t(", unread") else "" }),
                .selected = is_current,
            });
            if (c.interact(chip.index, .{ .focusable = true }).clicked) clicked = room.id;
            // The accent stays around the picture of the open one.
            const inset: f32 = if (is_current) 3 else 0;
            if (!avatars.picture(c, chip, room.avatar_url, side - 2 * inset, @max(0, sys.radius - inset))) {
                ui.text(c, Workspace.initial(room.title), .{ .size = 11, .weight = .bold, .color = sys.theme.text });
            }
            if (room.highlight_count > 0 or room.isUnread()) {
                ui.div(c).absolute().offset(side - 8, -1).size(9, 9).roundedFull().bg(if (room.highlight_count > 0) tk.mention else sys.theme.accent).border(tk.surface_low).borderW(1).end();
            }
        }
    }
    design.hLine(c, tk.outline_variant);
    return clicked;
}
