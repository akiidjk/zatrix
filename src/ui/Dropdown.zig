//! The menu that a button opens to choose one of a few things. One is open at a time, and `owner` tells
//! whose it is.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Dropdown = @This();
const Text = []const u8;

/// Where it is open.
at: ?ui.Rect = null,
owner: u64 = 0,
/// What had the keyboard before.
focus: u64 = 0,

/// Opens it at the button that was just used.
pub fn open(self: *Dropdown, c: *ui.Context, owner: Text) void {
    self.openAt(c, owner, c.rects.get(c.focus) orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y });
}

/// Opens it where `ContextMenu.asked` says.
pub fn openAt(self: *Dropdown, c: *ui.Context, owner: Text, at: ui.Rect) void {
    self.* = .{ .at = at, .owner = hashOf(owner), .focus = c.focus };
    // Its keys are not for the composer.
    c.focus = 0;
    c.changed = true;
}

pub fn close(self: *Dropdown, c: *ui.Context) void {
    if (self.at == null) return;
    c.focus = self.focus;
    self.* = .{};
    c.changed = true;
}

pub fn isOpenFor(self: *const Dropdown, owner: Text) bool {
    return self.at != null and self.owner == hashOf(owner);
}

fn hashOf(owner: Text) u64 {
    return std.hash.Wyhash.hash(0, owner);
}

/// The index of what the user chose, which also closes it.
pub fn view(self: *Dropdown, c: *ui.Context, sys: design.System, title: Text, entries: []const design.MenuEntry) ?usize {
    const it = design.menu(c, sys, "dropdown", self.at orelse return null, title, null, entries);
    if (it.chosen != null or it.beside) self.close(c);
    return it.chosen;
}

/// The button of a choice, with what is chosen now. `name` says what the choice is about.
pub fn button(self: *Dropdown, c: *ui.Context, sys: design.System, owner: Text, name: Text, current: Text) void {
    const tk = sys.tokens;
    ui.key(c, owner);
    const box = ui.div(c).row().w(168).h(30).px(10).gap(6).itemsCenter().rounded(sys.radius).bg(tk.surface).border(if (self.isOpenFor(owner)) tk.outline else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = c.print("{s}, {s}", .{ name, current }) });
    const it = c.interact(box.index, .{ .focusable = true });
    const words = ui.div(c).row().grow().minW(0).clip();
    ui.text(c, current, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
    words.end();
    design.icon(c, .chevron_down, 14, tk.on_surface_variant);
    if (it.clicked) self.open(c, owner);
}
