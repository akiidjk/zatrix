//! The bar over the timeline that looks for a text in the messages loaded there.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const TimelineRows = @import("TimelineRows.zig");
const TimelineFind = @This();
const Text = []const u8;

is_open: bool = false,
query: ui.TextBuffer = .{},
/// The key of the row that the user is at.
active: ?u64 = null,
/// The query that `active` was chosen for, by its hash.
asked: u64 = 0,
/// The row to scroll to.
jump: ?u64 = null,

/// Rows of the timeline, from the oldest.
pub const Found = struct {
    rows: []const usize = &.{},
    /// Index into `rows`.
    active: usize = 0,

    pub const Mark = enum { none, match, active };

    pub fn mark(self: Found, row: usize) Mark {
        const index = std.mem.findScalar(usize, self.rows, row) orelse return .none;
        return if (index == self.active) .active else .match;
    }
};

pub const Output = enum { none, close, all_rooms };

pub fn deinit(self: *TimelineFind) void {
    self.query.deinit();
    self.* = .{};
}

/// Shows the bar with the keyboard in it. The last query stays until the room changes.
pub fn open(self: *TimelineFind) void {
    self.is_open = true;
    self.query.focus();
}

pub fn close(self: *TimelineFind) void {
    self.is_open = false;
    self.active = null;
    self.asked = 0;
    self.jump = null;
}

/// Forgets the query too.
pub fn roomChanged(self: *TimelineFind) void {
    self.close();
    self.query.set("");
}

/// What matches the query now. A new query goes to the first match from `top` on, the first row in
/// view, or else to the last one before it.
// ponytail: reads every loaded message in each frame while the bar is open. Keep the result until
// the messages change if that ever shows in a profile.
pub fn update(self: *TimelineFind, a: std.mem.Allocator, rows: *const TimelineRows, messages: []const Inbox.Message, members: []const Inbox.RoomMember, top: ?usize) Found {
    const query = std.mem.trim(u8, self.query.text(), " \t");
    const hash = std.hash.Wyhash.hash(0, query);
    const is_new = hash != self.asked;
    self.asked = hash;
    var list: std.ArrayList(usize) = .empty;
    if (query.len > 0) for (rows.rows.items, 0..) |row, index| {
        if (matches(messages[row.message orelse continue], members, query)) list.append(a, index) catch return .{};
    };
    if (list.items.len == 0) {
        self.active = null;
        return .{};
    }
    const known = if (self.active) |key| for (list.items, 0..) |row, index| {
        if (rows.keys.items[row] == key) break index;
    } else null else null;
    const active = known orelse for (list.items, 0..) |row, index| {
        if (row >= top orelse 0) break index;
    } else list.items.len - 1;
    self.active = rows.keys.items[list.items[active]];
    if (is_new) self.jump = self.active;
    return .{ .rows = list.items, .active = active };
}

/// What the app says in place of a message is no part of it. The server of a sender counts only if
/// the query is about a whole Matrix ID, or its name would find everyone there.
// ponytail: folds ASCII case only, as `client/Search.zig` does.
fn matches(m: Inbox.Message, members: []const Inbox.RoomMember, query: Text) bool {
    if (m.pin != null or m.call != null) return false;
    const is_readable = !m.redacted and (!m.encrypted or m.decrypted);
    // A match would give away what a spoiler hides.
    if (is_readable and m.segments.len == 0 and std.ascii.findIgnoreCase(m.body, query) != null) return true;
    for (m.segments) |segment| if (is_readable and std.ascii.findIgnoreCase(segment.spoiler orelse segment.text, query) != null) return true;
    if (Inbox.nameOf(members, m.sender)) |name| if (std.ascii.findIgnoreCase(name, query) != null) return true;
    const sender = if (std.mem.findAny(u8, query, "@:") != null) m.sender else design.localpart(m.sender);
    return std.ascii.findIgnoreCase(sender, query) != null;
}

/// Goes one match on or back, around the ends.
fn step(self: *TimelineFind, keys: []const u64, found: Found, forward: bool) void {
    const count = found.rows.len;
    if (count == 0) return;
    self.active = keys[found.rows[(found.active + if (forward) 1 else count - 1) % count]];
    self.jump = self.active;
}

pub fn view(self: *TimelineFind, c: *ui.Context, sys: design.System, rows: *const TimelineRows, found: Found) Output {
    const tk = sys.tokens;
    var out: Output = .none;
    ui.key(c, "timeline-find");
    const bar = ui.div(c).row().wFull().h(44).px(if (c.size.w < design.space.compact_breakpoint) 8 else 16).itemsCenter().gap(6).bg(tk.surface_low);
    design.icon(c, .search, 15, tk.on_surface_variant);
    const field = ui.textField(c, &self.query, .{ .placeholder = sys.t("Find in this room…"), .width = .fill, .size = sys.control });
    const has_query = std.mem.trim(u8, self.query.text(), " \t").len > 0;
    if (has_query and !field.changed) ui.text(c, if (found.rows.len == 0) sys.t("No matches") else c.print("{d} / {d}", .{ found.active + 1, found.rows.len }), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
    var forward: ?bool = if (field.submitted) !c.input.shift else null;
    if (design.iconButton(c, "find-previous", .chevron_up, false, sys, sys.t("Previous match (Shift+Enter)"))) forward = false;
    if (design.iconButton(c, "find-next", .chevron_down, false, sys, sys.t("Next match (Enter)"))) forward = true;
    if (forward) |on| self.step(rows.keys.items, found, on);
    if (ui.button(c, sys.t("All rooms"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) out = .all_rooms;
    if (design.iconButton(c, "find-close", .close, false, sys, sys.t("Close find (Escape)"))) out = .close;
    bar.end();
    design.hLine(c, tk.outline_variant);
    if (field.changed or forward != null or out != .none) c.changed = true;
    return out;
}
