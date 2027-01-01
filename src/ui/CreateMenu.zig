//! The menu of what can be started from here: at Home, or in a Space. It only says what the user
//! chose, and the workspace does it.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const CreateMenu = @This();
const gpa = std.heap.c_allocator;

/// Where it is open.
at: ?ui.Rect = null,
offers: Offers = .all,
/// Optional target Space override (e.g. a sub-space's `+` button in the sidebar).
space_id: ?[]u8 = null,
/// Hash of the trigger button that opened this menu, so only that button shows active state.
caller: u64 = 0,
/// What had the keyboard before.
focus: u64 = 0,

/// Beside the rooms of the list it is only about rooms, as Spaces and chats have a button of their own
/// there. Where nothing else offers those, it has it all.
pub const Offers = enum { all, rooms };

pub const Choice = enum { message, room, call, space, subspace, join, explore, add_room, add_space, invite };

pub const Data = struct {
    /// The Space that the room list shows, or null for Home.
    space: ?Inbox.Space,
    /// There is a server.
    is_live: bool,
};

pub fn deinit(self: *CreateMenu) void {
    if (self.space_id) |id| gpa.free(id);
    self.* = .{};
}

/// Whether the menu is currently open for `caller`.
pub fn isOpenFor(self: *const CreateMenu, caller: []const u8) bool {
    return self.at != null and self.caller == std.hash.Wyhash.hash(0, caller);
}

/// Opens it at the button that was just used.
pub fn open(self: *CreateMenu, c: *ui.Context, offers: Offers) void {
    self.openAt(c, offers, c.rects.get(c.focus) orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y });
}

/// Opens it from a named trigger button so only that button highlights as active.
pub fn openFrom(self: *CreateMenu, c: *ui.Context, offers: Offers, caller: []const u8) void {
    self.open(c, offers);
    self.caller = std.hash.Wyhash.hash(0, caller);
}

/// Opens it for a specific Space (such as a sub-space category in the sidebar).
pub fn openForSpace(self: *CreateMenu, c: *ui.Context, offers: Offers, space_id: []const u8) void {
    const copy = gpa.dupe(u8, space_id) catch return;
    self.open(c, offers);
    self.space_id = copy;
    self.caller = std.hash.Wyhash.hash(0, space_id);
}

/// Opens it where `ContextMenu.asked` says.
pub fn openAt(self: *CreateMenu, c: *ui.Context, offers: Offers, at: ui.Rect) void {
    if (self.space_id) |id| gpa.free(id);
    self.* = .{ .offers = offers, .at = at, .focus = c.focus };
    // Its keys are not for the composer.
    c.focus = 0;
    c.changed = true;
}

pub fn close(self: *CreateMenu, c: *ui.Context) void {
    if (self.at == null) return;
    c.focus = self.focus;
    self.deinit();
    c.changed = true;
}

/// What the user chose, which also closes it.
pub fn view(self: *CreateMenu, c: *ui.Context, sys: design.System, data: Data) ?Choice {
    const at = self.at orelse return null;
    const can_add = if (data.space) |space| space.can_add else false;
    const all = self.offers == .all;
    // A Space that cannot be changed gets the general options rather than an empty menu.
    const general = data.space == null or (!can_add and (!all or !data.is_live));
    const offers = [_]struct { bool, Choice, design.MenuEntry }{
        .{ can_add, .room, .{ .label = sys.t("New room in this Space"), .icon = .plus } },
        .{ can_add, .call, .{ .label = sys.t("New voice and video room in this Space"), .icon = .video } },
        .{ can_add, .subspace, .{ .label = sys.t("New sub-space in this Space"), .icon = .spaces } },
        .{ can_add, .add_room, .{ .label = sys.t("Add an existing room"), .icon = .link } },
        .{ can_add, .add_space, .{ .label = sys.t("Add an existing Space"), .icon = .link } },
        .{ all and data.space != null and data.is_live, .invite, .{ .label = sys.t("Invite people"), .icon = .users } },
        .{ all and data.is_live, .message, .{ .label = sys.t("Direct message"), .icon = .message_plus, .apart = data.space != null } },
        .{ general, .room, .{ .label = sys.t("New room"), .icon = .tag } },
        .{ general, .call, .{ .label = sys.t("Voice and video room"), .icon = .video } },
        .{ all and general, .space, .{ .label = sys.t("New Space"), .icon = .spaces } },
        .{ general, .join, .{ .label = sys.t("Join a room by address"), .icon = .link, .apart = true } },
        .{ general, .explore, .{ .label = sys.t("Explore public rooms"), .icon = .search } },
    };
    var entries: [offers.len]design.MenuEntry = undefined;
    var choices: [offers.len]Choice = undefined;
    var n: usize = 0;
    for (offers) |offer| if (offer[0]) {
        choices[n] = offer[1];
        entries[n] = offer[2];
        n += 1;
    };
    const it = design.menu(c, sys, "create-menu", at, if (data.space) |space| design.clip(space.title) else sys.t("Create or join"), null, entries[0..n]);
    if (it.chosen == null and !it.beside) return null;
    self.close(c);
    return if (it.chosen) |index| choices[index] else null;
}
