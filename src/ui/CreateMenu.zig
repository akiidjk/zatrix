//! The menu of what can be started from here: at Home, or in a Space. It only says what the user
//! chose, and the workspace does it.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const CreateMenu = @This();

/// Where it is open.
at: ?ui.Rect = null,
/// What had the keyboard before.
focus: u64 = 0,

pub const Choice = enum { message, room, space, join, explore, add_room, invite };

pub const Data = struct {
    /// The Space that the room list shows, or null for Home.
    space: ?Inbox.Space,
    /// There is a server.
    is_live: bool,
};

/// Opens it at the button that was just used.
pub fn open(self: *CreateMenu, c: *ui.Context) void {
    self.* = .{ .at = c.rects.get(c.focus) orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y }, .focus = c.focus };
    // Its keys are not for the composer.
    c.focus = 0;
    c.changed = true;
}

pub fn close(self: *CreateMenu, c: *ui.Context) void {
    if (self.at == null) return;
    c.focus = self.focus;
    self.* = .{};
    c.changed = true;
}

/// What the user chose, which also closes it.
pub fn view(self: *CreateMenu, c: *ui.Context, sys: design.System, data: Data) ?Choice {
    const at = self.at orelse return null;
    const can_add = if (data.space) |space| space.can_add else false;
    // Preview Spaces cannot be changed, so fall back to the general options rather than an empty menu.
    const general = data.space == null or (!data.is_live and !can_add);
    const offers = [_]struct { bool, Choice, design.MenuEntry }{
        .{ can_add, .room, .{ .label = "New room in this Space", .icon = .plus } },
        .{ can_add, .add_room, .{ .label = "Add an existing room", .icon = .link } },
        .{ data.space != null and data.is_live, .invite, .{ .label = "Invite people", .icon = .users } },
        .{ data.is_live, .message, .{ .label = "Direct message", .icon = .message_plus, .apart = data.space != null } },
        .{ general, .room, .{ .label = "New room", .icon = .tag } },
        .{ general, .space, .{ .label = "New Space", .icon = .spaces } },
        .{ general, .join, .{ .label = "Join a room by address", .icon = .link, .apart = true } },
        .{ general, .explore, .{ .label = "Explore public rooms", .icon = .search } },
    };
    var entries: [offers.len]design.MenuEntry = undefined;
    var choices: [offers.len]Choice = undefined;
    var n: usize = 0;
    for (offers) |offer| if (offer[0]) {
        choices[n] = offer[1];
        entries[n] = offer[2];
        n += 1;
    };
    const it = design.menu(c, sys, "create-menu", at, if (data.space) |space| design.clip(space.title) else "Create or join", null, entries[0..n]);
    if (it.chosen == null and !it.beside) return null;
    self.close(c);
    return if (it.chosen) |index| choices[index] else null;
}
