//! Changes the password of the account or ends it: two cards in the settings, and a dialog that asks
//! for what the server wants to know first. A server with OAuth 2.0 does both on its own page only.
//! It submits its own worker actions and consumes their outcomes.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const i18n = @import("../i18n.zig");
const Inbox = @import("../Inbox.zig");
const session_mod = @import("../session.zig");
const Dialog = @import("Dialog.zig");
const MessageText = @import("MessageText.zig");
const OwnDevices = @import("OwnDevices.zig");
const AccountSecurity = @This();
const Text = []const u8;

const max_password = 512;

pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    user_id: Text,
};

/// What the cards ask for.
pub const Asked = enum { none, change_password, deactivate, open_page, open_deactivation_page, retry };

pub const Kind = enum { password, deactivation };

/// The dialog is open while this is set.
kind: ?Kind = null,
stage: enum { form, password, browser, unsupported } = .form,
/// What the dialog keeps of the server. Wiped when freed.
arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
/// The login session of the server, which the next request continues.
session: ?Text = null,
/// The page of the `browser` stage.
url: Text = "",
/// Kept until the server has it, as the request is repeated with the current one.
new_password: ui.TextBuffer = .{},
repeated: ui.TextBuffer = .{},
current: ui.TextBuffer = .{},
sign_out_others: bool = true,
/// The Matrix ID, typed to confirm.
typed_id: ui.TextBuffer = .{},
erase: bool = false,
running: ?u64 = null,
locale: i18n.Locale = .en,
failure_buf: [256]u8 = undefined,
failure: ?Text = null,

pub fn isOpen(self: *const AccountSecurity) bool {
    return self.kind != null;
}

pub fn buffers(self: *AccountSecurity) [4]*ui.TextBuffer {
    return .{ &self.new_password, &self.repeated, &self.current, &self.typed_id };
}

pub fn open(self: *AccountSecurity, kind: Kind) void {
    self.close();
    // Growing while the user types would leave copies in freed memory.
    for ([_]*ui.TextBuffer{ &self.new_password, &self.repeated, &self.current }) |secret| {
        secret.buf.ensureTotalCapacityPrecise(std.heap.c_allocator, 2 * max_password) catch return;
        secret.secret = true;
    }
    self.kind = kind;
    if (kind == .password) self.new_password.focus() else self.typed_id.focus();
}

/// Forgets everything. The answer of a request that still runs is then not for this dialog.
pub fn close(self: *AccountSecurity) void {
    self.wipePasswords();
    for (self.buffers()) |buffer| buffer.deinit();
    self.arena.deinit();
    self.* = .{};
}

pub const deinit = close;

fn wipe(buffer: *ui.TextBuffer) void {
    std.crypto.secureZero(u8, buffer.buf.allocatedSlice());
    buffer.clear();
}

fn wipePasswords(self: *AccountSecurity) void {
    for ([_]*ui.TextBuffer{ &self.new_password, &self.repeated, &self.current }) |secret| wipe(secret);
}

fn say(self: *AccountSecurity, comptime format: Text, args: anytype) void {
    self.failure = self.locale.bufPrint(&self.failure_buf, format, args) catch self.locale.t("That did not work.");
}

/// What is wrong with the new password, once that can be told.
fn problem(self: *const AccountSecurity) ?Text {
    const password = self.new_password.text();
    if (password.len > max_password) return self.locale.t("This password is too long.");
    if (!std.unicode.utf8ValidateSlice(password) or std.mem.findScalar(u8, password, 0) != null) return self.locale.t("This password cannot be used.");
    if (self.repeated.text().len > 0 and !std.mem.eql(u8, password, self.repeated.text())) return self.locale.t("The passwords are not the same.");
    return null;
}

fn isComplete(self: *const AccountSecurity, env: Env) bool {
    return switch (self.stage) {
        .form => switch (self.kind.?) {
            .password => self.new_password.text().len > 0 and self.repeated.text().len > 0 and self.problem() == null,
            .deactivation => std.mem.eql(u8, std.mem.trim(u8, self.typed_id.text(), " \t\r\n"), env.user_id),
        },
        .password => self.current.text().len > 0 and self.current.text().len <= max_password,
        .browser => self.session != null,
        .unsupported => false,
    };
}

fn submit(self: *AccountSecurity, env: Env) void {
    if (self.running != null or !self.isComplete(env)) return;
    const auth: ?matrix.uia.UiaAuth = switch (self.stage) {
        .form => null,
        .password => .{ .password = .{ .user = env.user_id, .password = self.current.text(), .session = self.session } },
        .browser => .{ .session_only = .{ .session = self.session.? } },
        .unsupported => unreachable,
    };
    self.failure = null;
    self.running = env.worker.submit(switch (self.kind.?) {
        .password => .{ .change_password = .{ .new_password = self.new_password.text(), .logout_devices = self.sign_out_others, .auth = auth } },
        .deactivation => .{ .deactivate_account = .{ .erase = self.erase, .auth = auth } },
    });
    wipe(&self.repeated);
    wipe(&self.current);
    if (self.running == null) self.restart("The request could not be queued.", .{});
}

/// Back to the form, which has to be filled in anew.
fn restart(self: *AccountSecurity, comptime format: Text, args: anytype) void {
    self.wipePasswords();
    self.stage = .form;
    self.session = null;
    self.say(format, args);
    if (self.kind == .password) self.new_password.focus();
}

/// True if the action was from the dialog as it is now. Closes it once the server did what was asked.
pub fn complete(self: *AccountSecurity, action: *const Inbox.Action) bool {
    if (self.running == null or self.running != action.id) return false;
    self.running = null;
    switch (action.outcome.?) {
        .done, .deactivated => self.close(),
        .challenge => |challenge| {
            const a = self.arena.allocator();
            self.session = if (challenge.session) |session| a.dupe(u8, session) catch null else null;
            self.stage = switch (challenge.stage) {
                .password => .password,
                .browser => |url| stage: {
                    self.url = a.dupe(u8, url) catch break :stage .unsupported;
                    break :stage .browser;
                },
                .unsupported => .unsupported,
            };
            if (self.stage == .password) self.current.focus();
            if (self.stage == .unsupported) self.wipePasswords();
            if (challenge.refused) switch (self.stage) {
                .password => self.say("Wrong password. Enter it again.", .{}),
                else => self.say("The step in the browser is not finished yet. Finish it there, and then continue.", .{}),
            };
        },
        .failed => |failure| switch (failure.kind) {
            .weak_password => self.restart("The server refused this password because it is too weak. Choose another one.", .{}),
            .rate_limited => if (failure.retry_after_ms) |ms|
                self.restart("Too many requests. Try again in {d} s.", .{std.math.divCeil(u64, ms, 1000) catch unreachable})
            else
                self.restart("Too many requests. Try again later.", .{}),
            .offline => self.restart("You are offline. Try again once the connection is back.", .{}),
            // The server may have done it before the answer got lost.
            .network, .invalid_response => if (self.kind == .password)
                self.restart("The answer of the server got lost, so your password may be the new one already.", .{})
            else
                self.restart("The answer of the server got lost, so your account may be deactivated already.", .{}),
            else => |kind| self.restart("That did not work: {s}.", .{self.locale.tr(kind.text())}),
        },
        else => self.restart("That did not work.", .{}),
    }
    return true;
}

pub fn view(self: *AccountSecurity, c: *ui.Context, sys: design.System, env: Env) void {
    self.locale = sys.locale;
    const kind = self.kind.?;
    const is_running = self.running != null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "account-security",
        .title = if (kind == .password) sys.t("Change password") else sys.t("Deactivate your account?"),
        .busy = is_running,
        .failure = if (self.failure) |text| c.print("{s}", .{text}) else null,
    });
    defer dialog.end();
    var confirmed = false;
    if (is_running) {
        // Nothing here may change what the next request repeats.
        words(c, sys, sys.t("Waiting for the server…"));
    } else switch (self.stage) {
        .form => confirmed = if (kind == .password) self.passwordForm(c, sys) else self.deactivationForm(c, sys, env.user_id),
        .password => {
            words(c, sys, if (kind == .password) sys.t("The server asks for your current password first.") else sys.t("The server asks for your password first. Your account ends once it is right."));
            confirmed = sys.field(c, &self.current, sys.t("Current password"), sys.t("Password of your account"), true);
        },
        .browser => {
            words(c, sys, sys.t("The server asks you to confirm this in the browser. Come back when you are done, and then continue."));
            const row = ui.div(c).row().wFull();
            defer row.end();
            if (ui.button(c, sys.t("Open in browser"), .{ .variant = .secondary, .size = 13, .focusable = true }).clicked) {
                self.failure = null;
                if (!MessageText.open_url(self.url)) self.say("The browser could not be opened.", .{});
                c.changed = true;
            }
        },
        .unsupported => words(c, sys, sys.t("This server asks for a step that Zatrix does not support. Use another Matrix client, or the website of your homeserver.")),
    }

    dialog.footer(c, sys);
    if (ui.button(c, if (is_running) sys.t("Close") else sys.t("Cancel"), .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) dialog.closed = true;
    if (self.stage != .unsupported) {
        const text: Text = if (is_running) sys.t("Working…") else if (self.stage == .browser) sys.t("Continue") else if (kind == .password) sys.t("Change password") else sys.t("Deactivate account");
        if (ui.button(c, text, .{ .variant = if (kind == .password) .primary else .danger, .size = 13, .focusable = true, .disabled = is_running or !self.isComplete(env) }).clicked) confirmed = true;
    }
    if (dialog.closed) {
        // It may still wait for its turn, and then it is not sent at all.
        if (self.running) |id| _ = env.worker.cancelAction(env.io, id);
        self.close();
        c.changed = true;
    } else if (confirmed) {
        self.submit(env);
        c.changed = true;
    }
}

fn passwordForm(self: *AccountSecurity, c: *ui.Context, sys: design.System) bool {
    if (sys.field(c, &self.new_password, sys.t("New password"), sys.t("At least 8 characters are a good idea"), true)) {
        self.repeated.focus();
        c.changed = true;
    }
    const entered = sys.field(c, &self.repeated, sys.t("New password again"), sys.t("The same password"), true);
    if (self.problem()) |text| ui.text(c, text, .{ .size = 12, .color = sys.tokens.@"error", .wrap = true });
    _ = ui.checkbox(c, sys.t("Sign out other devices"), &self.sign_out_others);
    hint(c, sys, sys.t("Encrypted messages that only they can read are lost. This device stays signed in."));
    return entered;
}

fn deactivationForm(self: *AccountSecurity, c: *ui.Context, sys: design.System, user_id: Text) bool {
    {
        const tones = design.toneColors(sys, .danger);
        const box = ui.div(c).row().wFull().p(12).gap(10).rounded(sys.radius).bg(tones.bg).border(tones.border).borderW(1);
        defer box.end();
        design.icon(c, .warning, 16, tones.fg);
        const column = ui.div(c).column().grow().minW(0).gap(4);
        defer column.end();
        ui.text(c, sys.t("This cannot be undone"), .{ .size = 13, .weight = .semibold, .color = tones.fg, .wrap = true });
        ui.text(c, sys.t("You leave all rooms and are signed out everywhere. Nobody can sign in with this Matrix ID again, and it is never given to anyone else. Encrypted messages are lost."), .{ .size = 12, .color = tones.fg, .wrap = true });
    }
    _ = ui.checkbox(c, sys.t("Erase my message history"), &self.erase);
    hint(c, sys, sys.t("People who join your rooms later do not see your messages. Whoever has them already keeps them."));
    hint(c, sys, sys.t("Rooms stay stored on this device, without encryption."));
    ui.text(c, sys.t("To confirm, type your Matrix ID:"), .{ .size = 13, .wrap = true });
    ui.text(c, design.clip(user_id), .{ .size = 13, .mono = true, .wrap = true });
    return sys.field(c, &self.typed_id, sys.t("Your Matrix ID"), "@name:server", false);
}

/// The part of the account page. Nothing can be clicked that the server may not allow.
pub fn cards(c: *ui.Context, sys: design.System, management: OwnDevices.Management, is_offline: bool) Asked {
    var asked: Asked = .none;
    if (management != .here) {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, sys.t("Password and account"), .{ .size = sys.scaleFont(14), .weight = .semibold });
        switch (management) {
            .here => unreachable,
            .checking => hint(c, sys, if (is_offline) sys.t("You are offline, so nobody can tell how your account is managed.") else sys.t("Asking the server how your account is managed…")),
            .failed => {
                hint(c, sys, sys.t("The server did not say how your account is managed."));
                if (button(c, sys.t("Retry"), .secondary, is_offline)) asked = .retry;
            },
            .browser => {
                hint(c, sys, sys.t("Your server manages your account on its own page. Change your password or deactivate your account there."));
                const row = ui.div(c).row().wFull().gap(8).wrapRows(6);
                defer row.end();
                if (button(c, sys.t("Manage account in browser"), .secondary, false)) asked = .open_page;
                if (button(c, sys.t("Deactivate in browser"), .danger, false)) asked = .open_deactivation_page;
            },
            .elsewhere => hint(c, sys, sys.t("Your server manages your account on its own page, but does not say where. Look on the website of your homeserver to change your password or to deactivate your account.")),
        }
        return asked;
    }
    for ([_]struct { Text, Text, Text, Asked }{
        .{ sys.t("Password"), sys.t("Choose a new password for your account."), sys.t("Change password…"), .change_password },
        .{ sys.t("Deactivate account"), sys.t("Ends your account for good. This cannot be undone."), sys.t("Deactivate account…"), .deactivate },
    }) |entry| {
        ui.key(c, entry[0]);
        const card = design.sectionCard(c, sys);
        defer card.end();
        const row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12).wrapRows(8);
        defer row.end();
        const column = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, entry[0], .{ .size = 13, .weight = .semibold });
        hint(c, sys, entry[1]);
        column.end();
        if (button(c, entry[2], if (entry[3] == .deactivate) .danger else .secondary, is_offline)) asked = entry[3];
    }
    return asked;
}

fn button(c: *ui.Context, text: Text, variant: @FieldType(ui.ButtonOptions, "variant"), is_disabled: bool) bool {
    return ui.button(c, text, .{ .variant = variant, .size = 12, .focusable = true, .disabled = is_disabled }).clicked and !is_disabled;
}

fn hint(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = 12, .color = sys.tokens.on_surface_variant, .wrap = true });
}

fn words(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = 13, .color = sys.tokens.on_surface_variant, .wrap = true });
}
