//! The menu of a room or a Space, at the pointer after a right-click. It only says what the user
//! chose, and the workspace does it.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const RoomMenu = @This();
const Mode = Inbox.PushRules.Mode;
const Text = []const u8;
const gpa = std.heap.c_allocator;

const entry_h = 32;
const menu_w = 232;

const Page = enum { main, notify, spaces, leave };

/// The room or Space it is for.
id: ?[]u8 = null,
page: Page = .main,
at: ui.Rect = .{},
/// What had the keyboard before.
focus: u64 = 0,

pub const Choice = union(enum) {
    open,
    favourite: bool,
    notify: Mode,
    invite,
    settings,
    /// Lists the room in the Space with this ID, or takes it out.
    link: struct { space: Text, linked: bool },
    create_room,
    add_room,
    copy_link,
    copy_id,
    leave,
};

pub const Data = struct {
    rooms: []const Inbox.Room,
    spaces: []const Inbox.Space,
};

pub fn deinit(self: *RoomMenu) void {
    if (self.id) |id| gpa.free(id);
    self.* = .{};
}

pub fn open(self: *RoomMenu, c: *ui.Context, id: Text) void {
    const copy = gpa.dupe(u8, id) catch return;
    self.deinit();
    // The keyboard opens it from a button, wherever the pointer is.
    const button = if (c.focus_indicated) c.rects.get(c.focus) else null;
    self.* = .{ .id = copy, .at = button orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y }, .focus = c.focus };
    // Its keys are not for the composer.
    c.focus = 0;
    c.changed = true;
}

pub fn close(self: *RoomMenu, c: *ui.Context) void {
    if (self.id == null) return;
    c.focus = self.focus;
    self.deinit();
    c.changed = true;
}

/// Goes back a page, or closes it. False if there is no menu.
pub fn escape(self: *RoomMenu, c: *ui.Context) bool {
    if (self.id == null) return false;
    if (self.page == .main) self.close(c) else self.turn(c, .main);
    return true;
}

fn turn(self: *RoomMenu, c: *ui.Context, page: Page) void {
    self.page = page;
    c.focus = 0;
    c.changed = true;
}

const Entry = struct {
    label: Text,
    icon: design.Icon,
    /// Starts a new group.
    apart: bool = false,
    danger: bool = false,
    act: union(enum) { choose: Choice, turn: Page },
};

/// What the user chose. The menu stays open until `close`.
pub fn view(self: *RoomMenu, c: *ui.Context, sys: design.System, data: Data) ?Choice {
    const id = self.id orelse return null;
    const room = for (data.rooms) |room| {
        if (std.mem.eql(u8, room.id, id)) break room;
    } else null;
    const space = for (data.spaces) |space| {
        if (std.mem.eql(u8, space.id, id)) break space;
    } else null;
    // It was left meanwhile.
    if (room == null and space == null) {
        self.close(c);
        return null;
    }
    const title = if (room) |r| r.title else space.?.title;

    var entries: std.ArrayList(Entry) = .empty;
    self.fill(c.alloc(), &entries, room, space, data) catch return null;
    var h: f32 = 12 + 26;
    for (entries.items) |entry| h += entry_h + @as(f32, if (entry.apart) 9 else 0);
    if (self.page == .leave) h += 36;

    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    const pop = design.popover(c, sys, "room-menu", self.at, menu_w, h);
    defer pop.end();
    _ = pop.panel.p(6);
    {
        const head = ui.div(c).wFull().h(26).px(8).column().justifyCenter();
        ui.text(c, design.clip(title), .{ .size = 11, .weight = .semibold, .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
        head.end();
    }
    if (self.page == .leave) {
        const note = ui.div(c).wFull().h(36).px(8);
        ui.text(c, if (space != null) "You stay in its rooms." else "You may need an invite to come back.", .{ .size = 12, .color = sys.tokens.on_surface_variant, .wrap = true, .max_lines = 2 });
        note.end();
    }
    var ids: std.ArrayList(u64) = .empty;
    var chosen: ?Entry = null;
    for (entries.items, 0..) |entry, index| {
        if (entry.apart) {
            const line = ui.div(c).wFull().h(9).px(4).column().justifyCenter();
            design.hLine(c, sys.tokens.outline_variant);
            line.end();
        }
        ui.key(c, c.print("entry:{d}:{t}", .{ index, self.page }));
        const it = entryRow(c, sys, entry);
        ids.append(c.alloc(), it.id) catch {};
        if (it.clicked) chosen = entry;
    }
    if (ids.items.len > 0) if (design.takeListKey(c, false)) |key| {
        const n = ids.items.len;
        const at = std.mem.findScalar(u64, ids.items, c.focus);
        c.focus = ids.items[if (at) |i| (i + if (key == .up) n - 1 else 1) % n else if (key == .up) n - 1 else 0];
    };
    const entry = chosen orelse {
        if (pop.beside) self.close(c);
        return null;
    };
    switch (entry.act) {
        .choose => |choice| return choice,
        .turn => |page| {
            self.turn(c, page);
            return null;
        },
    }
}

fn fill(self: *const RoomMenu, a: std.mem.Allocator, out: *std.ArrayList(Entry), room: ?Inbox.Room, space: ?Inbox.Space, data: Data) !void {
    const favourite = if (room) |r| r.favourite else space.?.favourite;
    switch (self.page) {
        .main => {
            try out.append(a, .{ .label = "Open", .icon = if (space != null) .spaces else .forum, .act = .{ .choose = .open } });
            try out.append(a, .{ .label = if (favourite) "Remove from favourites" else "Add to favourites", .icon = .star, .act = .{ .choose = .{ .favourite = !favourite } } });
            if (room) |r| if (r.notify_mode != null) try out.append(a, .{ .label = "Notifications", .icon = .bell, .act = .{ .turn = .notify } });
            if (space) |s| if (s.can_add) {
                try out.append(a, .{ .label = "Create a room here", .icon = .plus, .apart = true, .act = .{ .choose = .create_room } });
                try out.append(a, .{ .label = "Add an existing room", .icon = .link, .act = .{ .choose = .add_room } });
            };
            try out.append(a, .{ .label = "Invite people", .icon = .users, .apart = true, .act = .{ .choose = .invite } });
            if (room != null) for (data.spaces) |s| if (s.can_add) {
                try out.append(a, .{ .label = "Spaces", .icon = .spaces, .act = .{ .turn = .spaces } });
                break;
            };
            try out.append(a, .{ .label = if (space != null) "Space settings" else "Room settings", .icon = .settings, .act = .{ .choose = .settings } });
            try out.append(a, .{ .label = "Copy link", .icon = .link, .apart = true, .act = .{ .choose = .copy_link } });
            try out.append(a, .{ .label = "Copy ID", .icon = .id, .act = .{ .choose = .copy_id } });
            try out.append(a, .{ .label = if (space != null) "Leave Space" else "Leave room", .icon = .close, .apart = true, .danger = true, .act = .{ .turn = .leave } });
        },
        .notify => for ([_]struct { Mode, Text }{
            .{ .default, "As in the account" },
            .{ .all, "All messages" },
            .{ .mentions, "Mentions only" },
            .{ .mute, "Muted" },
        }) |mode| {
            try out.append(a, .{ .label = mode[1], .icon = if (room.?.notify_mode == mode[0]) .check_circle else .bell, .act = .{ .choose = .{ .notify = mode[0] } } });
        },
        .spaces => for (data.spaces) |s| if (s.can_add) {
            const linked = s.lists(room.?.id);
            try out.append(a, .{
                .label = try std.fmt.allocPrint(a, "{s} {s}", .{ if (linked) "Remove from" else "Add to", design.clip(s.title) }),
                .icon = if (linked) .check_circle else .plus,
                .act = .{ .choose = .{ .link = .{ .space = s.id, .linked = !linked } } },
            });
        },
        .leave => {
            try out.append(a, .{ .label = if (space != null) "Leave this Space" else "Leave this room", .icon = .close, .danger = true, .act = .{ .choose = .leave } });
            try out.append(a, .{ .label = "Stay", .icon = .chevron_left, .act = .{ .turn = .main } });
        },
    }
}

fn entryRow(c: *ui.Context, sys: design.System, entry: Entry) ui.Interaction {
    const tk = sys.tokens;
    const color = if (entry.danger) tk.@"error" else sys.theme.text;
    const row = ui.div(c).row().wFull().h(entry_h).px(8).gap(10).itemsCenter().rounded(design.radii.sm).bg(tk.surface_low).hover(if (entry.danger) tk.error_container else tk.surface_highest).control();
    defer row.end();
    ui.access.describe(c, row.index, .{ .role = .button, .label = entry.label });
    ui.text(c, entry.label, .{ .size = 13, .weight = .medium, .color = color, .truncate = .ellipsis });
    ui.spacer(c);
    design.icon(c, if (entry.act == .turn and !entry.danger) .chevron_right else entry.icon, 16, if (entry.danger) color else tk.on_surface_variant);
    return c.interact(row.index, .{ .focusable = true });
}
