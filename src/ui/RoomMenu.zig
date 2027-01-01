//! The menu of a room or a Space, at the pointer after a right-click. It only says what the user
//! chose, and the workspace does it.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Sections = @import("Sections.zig");
const Tags = Inbox.RoomActions;
const RoomMenu = @This();
const Mode = Inbox.PushRules.Mode;
const Text = []const u8;
const gpa = std.heap.c_allocator;

const Page = enum { main, notify, section, spaces, leave };

/// The room or Space it is for.
id: ?[]u8 = null,
page: Page = .main,
at: ui.Rect = .{},
/// What had the keyboard before.
focus: u64 = 0,

pub const Choice = union(enum) {
    /// The page of a Space.
    details,
    open,
    favourite: bool,
    marked_unread: bool,
    /// Moves a favourite Space up or down among the others.
    move: enum { up, down },
    low_priority: bool,
    /// Puts the room in this section and in no other.
    section: Sections.Section,
    new_section,
    /// Lists the room as a direct chat or not.
    direct: bool,
    notify: Mode,
    invite,
    settings,
    /// Writes the messages of a room to a file.
    export_chat,
    /// Lists the room in the Space with this ID, or takes it out.
    link: struct { space: Text, linked: bool },
    create_room,
    create_space,
    add_room,
    add_space,
    copy_link,
    copy_id,
    leave,
};

pub const Data = struct {
    rooms: []const Inbox.Room,
    spaces: []const Inbox.Space,
    sections: *const Sections.Choices,
    own_sections: []const Inbox.ElementSections.Section = &.{},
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

/// Opens the choice of what the room notifies.
pub fn openNotify(self: *RoomMenu, c: *ui.Context, id: Text) void {
    self.open(c, id);
    self.page = .notify;
}

/// Opens the question whether to leave the room, at `at` if that is known.
pub fn askLeave(self: *RoomMenu, c: *ui.Context, id: Text, at: ?ui.Rect) void {
    self.open(c, id);
    self.page = .leave;
    if (at) |rect| self.at = rect;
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
    on: ?bool = null,
    is_current: bool = false,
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
    self.fill(sys, c.alloc(), &entries, room, space, data) catch return null;
    const drawn = c.alloc().alloc(design.MenuEntry, entries.items.len) catch return null;
    for (drawn, entries.items) |*row, entry| row.* = .{
        .label = sys.tr(entry.label),
        .icon = entry.icon,
        .on = entry.on,
        .leads_on = entry.act == .turn and entry.act.turn != .main and !entry.danger,
        .is_current = entry.is_current,
        .apart = entry.apart,
        .danger = entry.danger,
    };
    const note: ?Text = switch (self.page) {
        .leave => if (space != null) sys.t("You stay in its rooms.") else sys.t("You may need an invite to come back."),
        // It can have several tags and still is in one place.
        .section => sys.fmt(c, "Now in {s}", .{Sections.Section.of(room.?).title(sys, data.own_sections)}),
        else => null,
    };
    const it = design.menu(c, sys, "room-menu", self.at, design.clip(title), note, drawn);
    const chosen = it.chosen orelse {
        if (it.beside) self.close(c);
        return null;
    };
    switch (entries.items[chosen].act) {
        .choose => |choice| return choice,
        .turn => |page| {
            self.turn(c, page);
            return null;
        },
    }
}

fn fill(self: *const RoomMenu, sys: design.System, a: std.mem.Allocator, out: *std.ArrayList(Entry), room: ?Inbox.Room, space: ?Inbox.Space, data: Data) !void {
    const favourite = if (room) |r| r.favourite else space.?.favourite;
    switch (self.page) {
        .main => {
            if (space != null) {
                try out.append(a, .{ .label = i18n.mark("Details"), .icon = .spaces, .act = .{ .choose = .details } });
                try out.append(a, .{ .label = i18n.mark("Open"), .icon = .forum, .act = .{ .choose = .open } });
            }
            if (room) |r| try out.append(a, .{ .label = if (r.marked_unread) i18n.mark("Mark as read") else i18n.mark("Mark as unread"), .icon = if (r.marked_unread) .check_circle else .mail, .act = .{ .choose = .{ .marked_unread = !r.marked_unread } } });
            try out.append(a, .{ .label = i18n.mark("Favourited"), .icon = .star, .on = favourite, .act = .{ .choose = .{ .favourite = !favourite } } });
            if (room) |r| {
                try out.append(a, .{ .label = i18n.mark("Low priority"), .icon = .arrow_down, .on = r.low_priority, .act = .{ .choose = .{ .low_priority = !r.low_priority } } });
                try out.append(a, .{ .label = i18n.mark("Move to"), .icon = .arrow_right, .act = .{ .turn = .section } });
                try out.append(a, .{ .label = i18n.mark("Open"), .icon = .go_to, .apart = true, .act = .{ .choose = .open } });
                if (r.notify_mode != null) try out.append(a, .{ .label = i18n.mark("Notifications"), .icon = if (r.notify_mode == .mute) .bell_off else .bell, .act = .{ .turn = .notify } });
            }
            if (space) |s| if (s.favourite) {
                var at: usize = 0;
                var count: usize = 0;
                for (data.spaces) |other| if (other.favourite) {
                    if (std.mem.eql(u8, other.id, s.id)) at = count;
                    count += 1;
                };
                if (at > 0) try out.append(a, .{ .label = i18n.mark("Move up"), .icon = .chevron_up, .act = .{ .choose = .{ .move = .up } } });
                if (at + 1 < count) try out.append(a, .{ .label = i18n.mark("Move down"), .icon = .chevron_down, .act = .{ .choose = .{ .move = .down } } });
            };
            if (space) |s| if (s.can_add) {
                try out.append(a, .{ .label = i18n.mark("Create a room here"), .icon = .plus, .apart = true, .act = .{ .choose = .create_room } });
                try out.append(a, .{ .label = i18n.mark("Create a sub-space here"), .icon = .spaces, .act = .{ .choose = .create_space } });
                try out.append(a, .{ .label = i18n.mark("Add an existing room"), .icon = .link, .act = .{ .choose = .add_room } });
                try out.append(a, .{ .label = i18n.mark("Add an existing Space"), .icon = .link, .act = .{ .choose = .add_space } });
            };
            try out.append(a, .{ .label = i18n.mark("Invite people"), .icon = .user_plus, .apart = true, .act = .{ .choose = .invite } });
            if (room) |r| {
                const is_direct = r.direct_user != null;
                try out.append(a, .{ .label = if (is_direct) i18n.mark("Unmark as Direct Message") else i18n.mark("Mark as Direct Message"), .icon = .users, .act = .{ .choose = .{ .direct = !is_direct } } });
                for (data.spaces) |s| if (s.can_add) {
                    try out.append(a, .{ .label = i18n.mark("Spaces"), .icon = .spaces, .act = .{ .turn = .spaces } });
                    break;
                };
            } else if (space) |child| {
                for (data.spaces) |parent| if (canLinkSpace(data.spaces, parent, child)) {
                    try out.append(a, .{ .label = i18n.mark("Spaces"), .icon = .spaces, .act = .{ .turn = .spaces } });
                    break;
                };
            }
            try out.append(a, .{ .label = if (space != null) i18n.mark("Space settings") else i18n.mark("Room settings"), .icon = .settings, .act = .{ .choose = .settings } });
            if (room != null) try out.append(a, .{ .label = i18n.mark("Export chat…"), .icon = .file_text, .act = .{ .choose = .export_chat } });
            try out.append(a, .{ .label = i18n.mark("Copy link"), .icon = .link, .apart = true, .act = .{ .choose = .copy_link } });
            try out.append(a, .{ .label = i18n.mark("Copy ID"), .icon = .id, .act = .{ .choose = .copy_id } });
            try out.append(a, .{ .label = if (space != null) i18n.mark("Leave Space") else i18n.mark("Leave room"), .icon = .log_out, .apart = true, .danger = true, .act = .{ .turn = .leave } });
        },
        .notify => for ([_]struct { Mode, Text }{
            .{ .default, i18n.mark("As in the account") },
            .{ .all, i18n.mark("All messages") },
            .{ .mentions, i18n.mark("Mentions only") },
            .{ .mute, i18n.mark("Muted") },
        }) |mode| {
            const is_current = room.?.notify_mode == mode[0];
            try out.append(a, .{ .label = mode[1], .icon = if (is_current) .check_circle else if (mode[0] == .mute) .bell_off else .bell, .is_current = is_current, .act = .{ .choose = .{ .notify = mode[0] } } });
        },
        .section => {
            const now: Sections.Section = .of(room.?);
            const natural: Sections.Section = .natural(room.?);
            const customs = try Sections.customTags(a, data.rooms, data.sections, data.own_sections);
            const targets = try a.alloc(Sections.Section, customs.len + 3);
            targets[0] = .{ .kind = .favourites };
            targets[1] = natural;
            for (targets[2..][0..customs.len], customs) |*target, tag| target.* = .{ .kind = .custom, .tag = tag };
            targets[targets.len - 1] = .{ .kind = .low_priority };
            for (targets) |target| {
                const is_current = now.eql(target);
                try out.append(a, .{ .label = target.label(data.own_sections), .icon = if (is_current) .check_circle else switch (target.kind) {
                    .favourites => .star,
                    .direct => .users,
                    .rooms => .forum,
                    .custom => .folder,
                    .low_priority => .arrow_down,
                }, .is_current = is_current, .act = .{ .choose = .{ .section = target } } });
            }
            try out.append(a, .{ .label = i18n.mark("New section…"), .icon = .plus, .apart = true, .act = .{ .choose = .new_section } });
        },
        .spaces => for (data.spaces) |s| {
            const target_id = if (room) |r| blk: {
                if (!s.can_add) continue;
                break :blk r.id;
            } else blk: {
                if (!canLinkSpace(data.spaces, s, space.?)) continue;
                break :blk space.?.id;
            };
            const linked = s.lists(target_id);
            try out.append(a, .{
                .label = try std.fmt.allocPrint(a, "{s} {s}", .{ if (linked) sys.t("Remove from") else sys.t("Add to"), design.clip(s.title) }),
                .icon = if (linked) .check_circle else .plus,
                .act = .{ .choose = .{ .link = .{ .space = s.id, .linked = !linked } } },
            });
        },
        .leave => {
            try out.append(a, .{ .label = if (space != null) i18n.mark("Leave this Space") else i18n.mark("Leave this room"), .icon = .log_out, .danger = true, .act = .{ .choose = .leave } });
            try out.append(a, .{ .label = i18n.mark("Stay"), .icon = .chevron_left, .act = .{ .turn = .main } });
        },
    }
}

/// Whether `child` can be linked into or unlinked from `parent` without forming a cycle.
fn canLinkSpace(spaces: []const Inbox.Space, parent: Inbox.Space, child: Inbox.Space) bool {
    if (!parent.can_add or std.mem.eql(u8, parent.id, child.id)) return false;
    return parent.lists(child.id) or !Inbox.Space.reachesSpace(spaces, child.id, parent.id);
}
