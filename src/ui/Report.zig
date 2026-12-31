//! The dialog that reports a message or a user to the administrators of the homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const Report = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

const max_reason = 1000;

/// Whom the report is about, while the dialog is open.
user_id: ?[]u8 = null,
/// Set for a report of a message.
message: ?struct { room: []u8, event_id: []u8 } = null,
reason: ui.TextBuffer = .{},
sending: ?u64 = null,
failure: ?Inbox.Action.Failure.Kind = null,

pub fn deinit(self: *Report) void {
    self.close();
    self.reason.deinit();
}

pub fn close(self: *Report) void {
    if (self.user_id) |user| gpa.free(user);
    if (self.message) |message| {
        gpa.free(message.room);
        gpa.free(message.event_id);
    }
    self.user_id = null;
    self.message = null;
    self.sending = null;
    self.failure = null;
    self.reason.set("");
}

pub fn openUser(self: *Report, c: *ui.Context, user_id: Text) void {
    self.close();
    self.user_id = gpa.dupe(u8, user_id) catch return;
    self.reason.focus();
    c.changed = true;
}

pub fn openMessage(self: *Report, c: *ui.Context, room: Text, m: Inbox.Message) void {
    self.openUser(c, m.sender);
    const room_copy = gpa.dupe(u8, room) catch return self.close();
    const event_id = gpa.dupe(u8, m.event_id.?) catch {
        gpa.free(room_copy);
        return self.close();
    };
    self.message = .{ .room = room_copy, .event_id = event_id };
}

/// Takes the answer to the report of the dialog. False if the dialog is no longer about it.
pub fn complete(self: *Report, action: *const Inbox.Action) bool {
    if (self.sending == null or self.sending.? != action.id) return false;
    self.sending = null;
    if (action.outcome.? == .failed) self.failure = action.outcome.?.failed.kind else self.close();
    return true;
}

pub fn view(self: *Report, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    // Copied, as the dialog can close before NanoUI draws it.
    const user = c.print("{s}", .{self.user_id orelse return});
    const busy = self.sending != null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "report",
        .title = if (self.message != null) sys.t("Report message") else sys.t("Report user"),
        .subtitle = design.knownPerson(c, worker.rooms.items, user).name,
        .busy = busy,
        .failure = if (self.failure) |kind| sys.fmt(c, "Could not send the report: {s}.", .{sys.tr(kind.text())}) else null,
    });
    defer dialog.end();
    ui.text(c, if (self.message != null)
        sys.t("The administrators of your homeserver get the ID of this message and your reason. In an encrypted room they cannot read the message itself. Its sender is not told.")
    else
        sys.t("The administrators of your homeserver get the ID of this user and your reason. The user is not told."), .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
    const is_short = self.reason.text().len <= max_reason;
    const entered = Dialog.field(c, sys, &self.reason, sys.t("Reason (optional)"), sys.t("What is wrong?"), if (is_short) null else sys.t("This reason is too long."));
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    const pressed = ui.button(c, if (busy) sys.t("Sending…") else sys.t("Report"), .{ .variant = .danger, .size = sys.size(.body), .focusable = true, .disabled = busy or !is_short }).clicked;
    if (dialog.closed) {
        self.close();
        c.changed = true;
    } else if ((pressed or entered) and !busy and is_short) {
        const text = std.mem.trim(u8, self.reason.text(), " \t\r\n");
        const reason: ?Text = if (text.len > 0) text else null;
        self.sending = worker.submit(if (self.message) |message|
            .{ .report_event = .{ .room_id = message.room, .event_id = message.event_id, .reason = reason } }
        else
            .{ .report_user = .{ .user_id = user, .reason = reason } });
        self.failure = if (self.sending == null) .internal else null;
        c.changed = true;
    }
}
