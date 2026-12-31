//! The signed-in accounts as the one on the screen shows them: a menu to switch or to add one, and the
//! call that another one has. `Accounts` fills it in every frame and does what it asks for.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Counts = @import("Tray.zig").Counts;
const AccountMenu = @This();
const Text = []const u8;

pub const Entry = struct {
    /// Which slot of `Accounts` it is.
    serial: u32,
    user_id: Text,
    counts: Counts = .{},
    is_current: bool = false,
};

pub const Request = union(enum) {
    /// The serial of the account to show.
    show: u32,
    add,
};

/// For this frame only. Empty in previews and in tests of one account, which then have no menu.
entries: []const Entry = &.{},
can_add: bool = true,
/// Of all accounts but this one.
others: Counts = .{},
/// Another account that has a call, or that someone calls.
call: ?struct { serial: u32, user_id: Text, is_ringing: bool } = null,
request: ?Request = null,
/// Where the menu is open.
at: ?ui.Rect = null,
/// What had the keyboard before.
focus: u64 = 0,

/// Opens it at the button that was just used.
pub fn open(self: *AccountMenu, c: *ui.Context) void {
    self.at = c.rects.get(c.focus) orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y };
    self.focus = c.focus;
    c.focus = 0;
    c.changed = true;
}

pub fn close(self: *AccountMenu, c: *ui.Context) void {
    if (self.at == null) return;
    c.focus = self.focus;
    self.at = null;
    c.changed = true;
}

/// The name of the button that opens it, which tells what waits in the other accounts.
pub fn label(self: *const AccountMenu, c: *ui.Context, sys: design.System) Text {
    const news = badge(c, sys, self.others) orelse return sys.t("Accounts");
    return c.print("{s}, {s}", .{ sys.t("Accounts"), news });
}

fn badge(c: *ui.Context, sys: design.System, counts: Counts) ?Text {
    if (counts.mentions > 0) return sys.fmt(c, "Mentions: {d}", .{counts.mentions});
    return if (counts.unread > 0) sys.fmt(c, "Unread: {d}", .{counts.unread}) else null;
}

pub fn view(self: *AccountMenu, c: *ui.Context, sys: design.System) void {
    const at = self.at orelse return;
    if (self.entries.len == 0) return self.close(c);
    const entries = c.alloc().alloc(design.MenuEntry, self.entries.len + 1) catch return self.close(c);
    for (self.entries, entries[0..self.entries.len]) |account, *entry| entry.* = .{
        .label = self.nameOf(account.user_id),
        .icon = if (account.is_current) .check_circle else .users,
        .monogram = @import("../Workspace.zig").initial(account.user_id),
        .badge = badge(c, sys, account.counts),
        .is_current = account.is_current,
    };
    entries[self.entries.len] = .{ .label = sys.t("Add account"), .icon = .plus, .apart = true };
    const note = if (self.can_add) null else sys.fmt(c, "Zatrix keeps up to {d} accounts signed in.", .{self.entries.len});
    const it = design.menu(c, sys, "account-menu", at, sys.t("Accounts"), note, entries[0 .. self.entries.len + @intFromBool(self.can_add)]);
    if (it.chosen == null and !it.beside) return;
    self.close(c);
    const index = it.chosen orelse return;
    if (index == self.entries.len) {
        self.request = .add;
    } else if (!self.entries[index].is_current) self.request = .{ .show = self.entries[index].serial };
}

/// The localpart, or the ID if another account has the same one elsewhere.
fn nameOf(self: *const AccountMenu, user_id: Text) Text {
    const name = design.localpart(user_id);
    for (self.entries) |other| {
        if (!std.mem.eql(u8, other.user_id, user_id) and std.mem.eql(u8, design.localpart(other.user_id), name)) return design.clip(user_id);
    }
    return design.clip(name);
}

/// Why no call can start here. Null while no other account is in one.
pub fn callNote(self: *const AccountMenu, c: *ui.Context, sys: design.System) ?Text {
    const call = self.call orelse return null;
    if (call.is_ringing) return null;
    return sys.fmt(c, "{s} is in a call. Another one can start after it.", .{self.nameOf(call.user_id)});
}

/// What goes on in another account, with a way there.
pub fn banner(self: *AccountMenu, c: *ui.Context, sys: design.System) void {
    const call = self.call orelse return;
    const words = self.callNote(c, sys) orelse sys.fmt(c, "Incoming call for {s}", .{self.nameOf(call.user_id)});
    if (!design.statusBanner(c, sys, .phone, words, sys.t("Switch account"), .info)) return;
    self.request = .{ .show = call.serial };
    c.changed = true;
}
