//! The email addresses and phone numbers of the account in the settings: a card with those that the
//! server lists. `AccountSecurity` has the dialogs that add and remove them.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Contacts = @This();
const Text = []const u8;

pub const ThreePid = matrix.account.ThreePid;

pub const Asked = union(enum) { none, add_email, add_phone, remove: ThreePid };

/// The last list of the server. It stays when a later request fails.
listed: ?Inbox.Action = null,
running: ?u64 = null,
failure: ?Inbox.Action.Failure.Kind = null,
/// The server is asked once it can be.
wanted: bool = false,
is_shown: bool = false,

pub fn deinit(self: *Contacts) void {
    if (self.listed) |*old| old.deinit();
    self.* = .{};
}

/// Called in every frame. `is_shown` is about the card.
pub fn poll(self: *Contacts, worker: *Inbox.Worker, is_shown: bool) void {
    if (is_shown and !self.is_shown) self.wanted = true;
    self.is_shown = is_shown;
    if (!is_shown or !self.wanted or self.running != null or !worker.ready or worker.offline) return;
    self.wanted = false;
    self.running = worker.submit(.list_contacts);
    self.failure = if (self.running == null) .storage else null;
}

/// Takes the action if it was from here.
pub fn complete(self: *Contacts, action: *Inbox.Action) bool {
    if (self.running != action.id) return false;
    self.running = null;
    const outcome = action.outcome.?;
    if (outcome == .contacts) {
        if (self.listed) |*old| old.deinit();
        self.listed = action.*;
        return true;
    }
    defer action.deinit();
    self.failure = if (outcome == .failed) outcome.failed.kind else .internal;
    if (self.failure == .offline) self.wanted = true;
    return true;
}

/// How people write it. The server keeps a phone number as its digits.
pub fn addressOf(c: *ui.Context, medium: Text, address: Text) Text {
    return if (std.mem.eql(u8, medium, "msisdn")) c.print("+{s}", .{design.clip(address)}) else design.clip(address);
}

pub fn view(self: *Contacts, c: *ui.Context, sys: design.System, is_offline: bool) Asked {
    var asked: Asked = .none;
    ui.key(c, "contacts");
    const card = design.sectionCard(c, sys);
    defer card.end();
    _ = sys.anchor(c, "Email addresses and phone numbers");
    ui.text(c, sys.t("Email addresses and phone numbers"), .{ .size = sys.size(.body), .weight = .semibold });
    hint(c, sys, sys.t("You can use them to get back into your account. They are not shown to other people."));
    if (self.failure) |kind| if (!is_offline) {
        ui.text(c, sys.fmt(c, "The server did not list them: {s}.", .{sys.tr(kind.text())}), .{ .size = sys.size(.label), .color = sys.tokens.warning, .wrap = true });
        const row = ui.div(c).row().wFull();
        defer row.end();
        if (button(c, sys, sys.t("Retry"), .secondary, false)) {
            self.wanted = true;
            c.changed = true;
        }
    };
    if (self.listed) |action| {
        const list = action.outcome.?.contacts;
        if (list.len == 0) hint(c, sys, sys.t("There are none yet."));
        for (list, 0..) |entry, index| {
            ui.key(c, c.print("contact:{d}", .{index}));
            const row = ui.div(c).row().wFull().itemsCenter().gap(12);
            defer row.end();
            const shown = addressOf(c, entry.medium, entry.address);
            const words = ui.div(c).column().grow().minW(0);
            ui.text(c, shown, .{ .size = sys.size(.body), .wrap = true });
            words.end();
            // The server takes no other kind.
            const is_known = std.mem.eql(u8, entry.medium, "email") or std.mem.eql(u8, entry.medium, "msisdn");
            if (is_known and button(c, sys, sys.t("Remove…"), .danger, is_offline)) asked = .{ .remove = entry };
        }
    } else if (self.failure == null) hint(c, sys, if (is_offline) sys.t("You are offline.") else sys.t("Asking the server…"));
    const row = ui.div(c).row().wFull().gap(8).wrapRows(6);
    defer row.end();
    if (button(c, sys, sys.t("Add email address…"), .secondary, is_offline)) asked = .add_email;
    if (button(c, sys, sys.t("Add phone number…"), .secondary, is_offline)) asked = .add_phone;
    return asked;
}

fn button(c: *ui.Context, sys: design.System, text: Text, variant: @FieldType(ui.ButtonOptions, "variant"), is_disabled: bool) bool {
    return ui.button(c, text, .{ .variant = variant, .size = sys.size(.label), .focusable = true, .disabled = is_disabled }).clicked and !is_disabled;
}

fn hint(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
}
