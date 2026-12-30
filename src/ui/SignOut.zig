//! Asks before a sign-out and says what would be lost: the room keys of this device go with it, so
//! encrypted history needs another verified device or a key backup.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const EncryptionSetup = @import("EncryptionSetup.zig");
const Dialog = @import("Dialog.zig");
const Device = @import("Devices.zig").Device;
const SignOut = @This();
const Text = []const u8;

/// Whether the server ends the session too, or it is only forgotten here because the server did not answer.
pub const Scope = enum { account, device };

pub const Env = struct {
    status: Inbox.Crypto.Status,
    is_offline: bool,
    setup: *const EncryptionSetup,
    /// Null until they are read.
    devices: ?[]const Device,
    device_id: Text,
};

pub const Risk = union(enum) {
    /// A build without encryption has no keys.
    no_encryption,
    /// The answers are on their way.
    checking,
    /// Nobody can say.
    unchecked,
    other_device,
    backed_up,
    /// How many keys are only here.
    not_backed_up: usize,
    no_backup,
};

pub const Choice = enum { none, sign_out, back_up, set_up_backup };

/// The dialog is open while this is set.
scope: ?Scope = null,

pub fn risk(env: Env) Risk {
    switch (env.status) {
        .disabled => return .no_encryption,
        .locked, .failed => return .unchecked,
        .closed, .ready => if (env.is_offline) return .unchecked,
    }
    for (env.devices orelse return .checking) |device| {
        // A signature that this device cannot check could be anybody's, so only a verified one counts.
        if (device.trust() == .verified and !std.mem.eql(u8, device.device_id, env.device_id)) return .other_device;
    }
    const backup = switch (env.setup.backupState()) {
        .checking => return .checking,
        .failed => return .unchecked,
        .known => |backup| backup,
    };
    if (!backup.on or !backup.recoverable) return .no_backup;
    return if (backup.backed_up < backup.total) .{ .not_backed_up = backup.total - backup.backed_up } else .backed_up;
}

pub fn view(self: *SignOut, c: *ui.Context, sys: design.System, env: Env) Choice {
    const scope = self.scope.?;
    const found = risk(env);
    var choice: Choice = .none;
    var dialog = Dialog.begin(c, sys, .{
        .key = "sign-out",
        .title = sys.t("Sign out?"),
        .subtitle = if (scope == .device) sys.t("On this device only") else null,
    });
    defer dialog.end();

    switch (found) {
        .no_encryption => say(c, sys, sys.t("This build has no encryption, so there are no message keys on this device to lose.")),
        .checking => say(c, sys, sys.t("Still checking your devices and your key backup…")),
        .unchecked => warn(c, sys, sys.t("Could not check your key backup"), if (env.is_offline)
            sys.t("You are offline, so nobody can tell whether your keys are backed up. Without a backup or another verified device, the encrypted history of this device may be lost.")
        else
            sys.t("Your devices and your key backup could not be checked. Without a backup or another verified device, the encrypted history of this device may be lost.")),
        .other_device => say(c, sys, sys.t("You stay signed in on another verified device, which can verify this one when you come back.")),
        .backed_up => say(c, sys, sys.t("All room keys of this device are backed up. You need your recovery key to read encrypted history when you sign in again, so make sure that you have it.")),
        .not_backed_up => |count| warn(c, sys, sys.t("Some keys are not backed up"), if (count == 1)
            sys.t("1 room key is only on this device. Messages that need it may stay unreadable after you sign out.")
        else
            sys.fmt(c, "{d} room keys are only on this device. Messages that need them may stay unreadable after you sign out.", .{count})),
        .no_backup => warn(c, sys, sys.t("You may lose your encrypted history"), sys.t("The keys of this device are in no backup that you could recover, and you have no other verified device. If you sign out now, encrypted messages may be lost for good.")),
    }
    if (scope == .device) say(c, sys, sys.t("The server could not be told, so this device stays in the list of your account."));
    say(c, sys, sys.t("Rooms stay stored on this device, without encryption, after you sign out."));

    dialog.footer(c, sys);
    const primary: ?struct { Text, Choice } = switch (found) {
        .not_backed_up => .{ sys.t("Back up now"), .back_up },
        .no_backup => .{ sys.t("Set up key backup"), .set_up_backup },
        else => null,
    };
    // A third button does not fit in a narrow window.
    if (primary == null and ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    const label: Text = if (primary != null or found == .checking) sys.t("Sign out anyway") else sys.t("Sign out");
    if (ui.button(c, label, .{ .variant = if (primary != null) .ghost else .danger, .size = sys.size(.body), .focusable = true }).clicked) choice = .sign_out;
    if (primary) |button| if (ui.button(c, button[0], .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) {
        choice = button[1];
    };
    if (dialog.closed) choice = .none;
    if (dialog.closed or choice != .none) {
        self.scope = null;
        c.changed = true;
    }
    return choice;
}

fn say(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
}

fn warn(c: *ui.Context, sys: design.System, title: Text, text: Text) void {
    const tc = design.toneColors(sys, .warning);
    const box = ui.div(c).row().wFull().p(12).gap(10).rounded(sys.radius).bg(tc.bg).border(tc.border).borderW(1);
    defer box.end();
    design.icon(c, .warning, 16, tc.fg);
    const words = ui.div(c).column().grow().minW(0).gap(4);
    defer words.end();
    ui.text(c, title, .{ .size = sys.size(.body), .weight = .semibold, .color = tc.fg, .wrap = true });
    ui.text(c, text, .{ .size = sys.size(.label), .color = tc.fg, .wrap = true });
}
