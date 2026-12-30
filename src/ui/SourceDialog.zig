//! The JSON of a message, to read and to copy.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const SourceDialog = @This();
const Text = []const u8;

/// The request, once it was sent. Its action has the texts.
asked: ?u64 = null,
action: ?Inbox.Action = null,
is_open: bool = false,

pub fn open(self: *SourceDialog, worker: *Inbox.Worker, room: Text, m: Inbox.Message) void {
    self.close();
    self.is_open = true;
    self.asked = worker.submit(.{ .event_source = .{ .room_id = room, .event_id = m.event_id orelse return, .position = m.position orelse return } });
}

/// Wipes the texts, which can be decrypted ones.
pub fn close(self: *SourceDialog) void {
    if (self.action) |*action| action.deinit();
    self.* = .{};
}

/// Takes the action if it is the one of the dialog.
pub fn complete(self: *SourceDialog, action: Inbox.Action) bool {
    if (self.asked == null or self.asked.? != action.id) return false;
    self.asked = null;
    self.action = action;
    return true;
}

pub fn view(self: *SourceDialog, c: *ui.Context, sys: design.System) void {
    const outcome: ?Inbox.Action.Outcome = if (self.action) |action| action.outcome else null;
    const source: ?Inbox.EventSource = if (outcome) |o| (if (o == .source) o.source else null) else null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "event-source",
        .title = sys.t("Message source"),
        .size = .wide,
        .failure = if (outcome) |o| (if (o == .failed) sys.fmt(c, "Could not read the message: {s}.", .{sys.tr(o.failed.kind.text())}) else null) else if (self.asked == null) sys.t("Could not read the message.") else null,
    });
    defer dialog.end();
    if (source) |found| {
        if (found.decrypted) |inner| section(c, sys, sys.t("Decrypted event"), inner);
        section(c, sys, if (found.decrypted != null) sys.t("Encrypted event, as the server has it") else sys.t("Event, as the server has it"), found.event);
        ui.text(c, sys.t("Keys and tokens are left out."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    } else if (self.asked != null) ui.text(c, sys.t("Reading the message…"), .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Copy JSON"), .{ .variant = .secondary, .size = sys.size(.body), .focusable = true, .disabled = source == null }).clicked) {
        if (source) |found| c.clipboard.write(c.clipboard.ctx, found.copy(c.alloc()) catch found.event);
    }
    if (ui.button(c, sys.t("Done"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed) {
        self.close();
        c.changed = true;
    }
}

fn section(c: *ui.Context, sys: design.System, title: Text, json: Text) void {
    ui.key(c, title);
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    ui.text(c, title, .{ .size = sys.size(.body), .weight = .semibold });
    const code = ui.div(c).column().wFull().px(10).py(8).rounded(design.radii.sm).bg(sys.tokens.surface_lowest).border(sys.tokens.outline_variant).borderW(1);
    defer code.end();
    c.node(code.index).style.selectable = true;
    // The action wipes its texts when the dialog closes, and NanoUI draws after that.
    ui.text(c, c.alloc().dupe(u8, json) catch "", .{ .size = sys.size(.label), .mono = true, .wrap = true });
}
