//! The menu of any text field: cut, copy, paste and select all. macOS has its own.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const ContextMenu = @import("ContextMenu.zig");
const Dropdown = @import("Dropdown.zig");
const TextMenu = @This();
const gpa = std.heap.c_allocator;

const Choice = enum { cut, copy, paste, select_all };

menu: Dropdown = .{},
/// The field it is for.
field: u64 = 0,
/// What the field gets once it has the keyboard again.
next: ?Choice = null,
/// It has it. Only then does it say whether it takes more than one line.
is_ready: bool = false,
is_multiline: bool = false,
readText: *const fn (std.mem.Allocator) anyerror!?[]u8 = systemText,

fn systemText(a: std.mem.Allocator) anyerror!?[]u8 {
    return nanoui.clipboard.readText(a);
}

/// Call before the fields are drawn.
pub fn begin(self: *TextMenu, c: *ui.Context) void {
    if (self.menu.at != null and c.shortcut(.{ .key = ui.Shortcut.escape })) self.menu.close(c);
    if (!self.is_ready) return;
    self.is_ready = false;
    const next = self.next orelse return;
    self.next = null;
    const op: ui.TextOp = switch (next) {
        .cut => .{ .command = .cut },
        .copy => .{ .command = .copy },
        .select_all => .{ .command = .select_all },
        .paste => .{
            .insert = (self.pasted(c) catch null) orelse {
                // The composer looks for a picture or files then.
                c.input.paste_no_text = true;
                return;
            },
        },
    };
    c.paste_op = next == .paste;
    c.input.ops = c.alloc().dupe(ui.TextOp, &.{op}) catch return;
    c.input.ops_field = self.field;
}

/// The text of the clipboard as the shortcut pastes it: a field of one line has blanks between them.
fn pasted(self: *const TextMenu, c: *ui.Context) !?[]const u8 {
    const text = try self.readText(gpa) orelse return null;
    defer gpa.free(text);
    if (text.len == 0) return null;
    const plain = try std.mem.replaceOwned(u8, c.alloc(), text, "\r\n", "\n");
    std.mem.replaceScalar(u8, plain, '\r', '\n');
    if (!self.is_multiline) std.mem.replaceScalar(u8, plain, '\n', ' ');
    return plain;
}

/// Call last in the window.
pub fn view(self: *TextMenu, c: *ui.Context, sys: design.System) void {
    if (sys.os == .macos) return;
    if (self.next != null and !self.is_ready) {
        const found = if (c.focused_text) |text| text.id == self.field else false;
        if (found) {
            self.is_ready = true;
            self.is_multiline = c.focused_multiline;
            c.frameIn(0);
        } else self.next = null;
    }
    if (self.menu.at == null) if (ContextMenu.askedField(c)) |asked| {
        self.menu.openAt(c, "text", asked.at);
        self.menu.focus = asked.id;
        self.field = asked.id;
    };
    if (self.menu.at == null) return;
    // Gone with its dialog.
    const field = ContextMenu.fieldOf(c, self.field) orelse return self.menu.close(c);
    const has_selection = if (c.edits.getPtr(self.field)) |edit| edit.caret != edit.anchor else false;
    const offers = [_]struct { bool, Choice, design.MenuEntry }{
        .{ has_selection and !field.password, .cut, .{ .label = sys.t("Cut"), .icon = .edit } },
        .{ has_selection and !field.password, .copy, .{ .label = sys.t("Copy"), .icon = .copy } },
        .{ true, .paste, .{ .label = sys.t("Paste"), .icon = .file_text } },
        .{ field.password or field.value.len > 0, .select_all, .{ .label = sys.t("Select all"), .icon = .rows, .apart = true } },
    };
    var entries: [offers.len]design.MenuEntry = undefined;
    var choices: [offers.len]Choice = undefined;
    var n: usize = 0;
    for (offers) |offer| if (offer[0]) {
        choices[n] = offer[1];
        entries[n] = offer[2];
        n += 1;
    };
    // What is behind it is not for screen readers.
    const over = c.nodes.items.len;
    var under = c.node(c.stack.getLast()).first_child;
    while (under < over) : (under = c.node(under).next) ui.access.hide(c, under);
    self.next = choices[self.menu.view(c, sys, design.clip(field.label), entries[0..n]) orelse return];
}
