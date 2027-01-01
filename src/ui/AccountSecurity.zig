//! Changes the password of the account, its email addresses and phone numbers, or ends it: cards in the
//! settings, and a dialog that asks for what the server wants to know first. A server with OAuth 2.0 does all of it on its own page only.
//! It submits its own worker actions and consumes their outcomes.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const i18n = @import("../i18n.zig");
const Inbox = @import("../Inbox.zig");
const session_mod = @import("../session.zig");
const Contacts = @import("Contacts.zig");
const Dialog = @import("Dialog.zig");
const MessageText = @import("MessageText.zig");
const OwnDevices = @import("OwnDevices.zig");
const AccountSecurity = @This();
const Text = []const u8;

const max_password = 512;
const max_address = 254;
const max_code = 64;

pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    user_id: Text,
};

/// What the cards ask for.
pub const Asked = union(enum) { none, change_password, deactivate, open_page, open_deactivation_page, retry, contact: Contacts.Asked };

pub const Kind = enum {
    password,
    deactivation,
    email,
    phone,
    /// Of an email address or phone number.
    removal,

    fn addsContact(self: Kind) bool {
        return self == .email or self == .phone;
    }
};

/// The dialog is open while this is set.
kind: ?Kind = null,
stage: enum {
    form,
    /// The server sent a message to `address`.
    message,
    password,
    browser,
    unsupported,
} = .form,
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
/// The new email address or phone number.
address: ui.TextBuffer = .{},
/// Two letters.
country: ui.TextBuffer = .{},
/// Of the message.
code: ui.TextBuffer = .{},
/// Null until the server sent a message.
validation: ?Inbox.Action.Account.Validation = null,
is_code_taken: bool = false,
send_attempt: u64 = 1,
/// What `removal` takes away.
removed: Inbox.Action.Account.RemoveContact = .{ .medium = "", .address = "" },
running: ?u64 = null,
locale: i18n.Locale = .en,
failure_buf: [256]u8 = undefined,
failure: ?Text = null,

pub fn isOpen(self: *const AccountSecurity) bool {
    return self.kind != null;
}

pub fn buffers(self: *AccountSecurity) [7]*ui.TextBuffer {
    return .{ &self.new_password, &self.repeated, &self.current, &self.typed_id, &self.address, &self.country, &self.code };
}

pub fn open(self: *AccountSecurity, kind: Kind) void {
    self.close();
    // Growing while the user types would leave copies in freed memory.
    for (self.secrets()) |secret| {
        secret.buf.ensureTotalCapacityPrecise(std.heap.c_allocator, 2 * max_password) catch return;
        secret.secret = true;
    }
    self.kind = kind;
    self.focusForm();
}

pub fn openRemoval(self: *AccountSecurity, medium: Text, address: Text) void {
    self.open(.removal);
    if (self.kind == null) return;
    const a = self.arena.allocator();
    self.removed = .{
        .medium = a.dupe(u8, medium) catch return self.close(),
        .address = a.dupe(u8, address) catch return self.close(),
    };
}

fn focusForm(self: *AccountSecurity) void {
    switch (self.kind.?) {
        .password => self.new_password.focus(),
        .deactivation => self.typed_id.focus(),
        .email, .phone => self.address.focus(),
        .removal => {},
    }
}

fn secrets(self: *AccountSecurity) [4]*ui.TextBuffer {
    return .{ &self.new_password, &self.repeated, &self.current, &self.code };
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
    for (self.secrets()) |secret| wipe(secret);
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
            .deactivation => std.mem.eql(u8, trimmed(&self.typed_id), env.user_id),
            .email => looksLikeEmail(trimmed(&self.address)),
            .phone => trimmed(&self.country).len == 2 and std.ascii.isAlphabetic(trimmed(&self.country)[0]) and std.ascii.isAlphabetic(trimmed(&self.country)[1]) and
                looksLikePhone(trimmed(&self.address)),
            .removal => true,
        },
        .message => !self.wantsCode() or (trimmed(&self.code).len > 0 and trimmed(&self.code).len <= max_code),
        .password => self.current.text().len > 0 and self.current.text().len <= max_password,
        .browser => self.session != null,
        .unsupported => false,
    };
}

fn trimmed(buffer: *const ui.TextBuffer) Text {
    return std.mem.trim(u8, buffer.text(), " \t\r\n");
}

/// The server knows better, so this only catches what cannot be one.
fn looksLikeEmail(text: Text) bool {
    const at = std.mem.findScalarLast(u8, text, '@') orelse return false;
    if (at == 0 or at + 1 == text.len or text.len > max_address or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte <= ' ' or byte == 0x7f) return false;
    return true;
}

fn looksLikePhone(text: Text) bool {
    var digits: usize = 0;
    for (text) |byte| switch (byte) {
        '0'...'9' => digits += 1,
        '+', '-', ' ', '(', ')', '.', '/' => {},
        else => return false,
    };
    return digits >= 3 and text.len <= 32;
}

fn wantsCode(self: *const AccountSecurity) bool {
    return self.validation.?.submit_url != null and !self.is_code_taken;
}

/// Has the server send its message, again if there was one.
fn askMessage(self: *AccountSecurity, env: Env) void {
    var country: [2]u8 = undefined;
    self.failure = null;
    self.running = env.worker.submit(.{ .prove_contact = .{
        .contact = if (self.kind == .email) .{ .email = trimmed(&self.address) } else .{ .phone = .{
            .country = std.ascii.upperString(&country, trimmed(&self.country)),
            .number = trimmed(&self.address),
        } },
        .client_secret = if (self.validation) |validation| validation.client_secret else null,
        .send_attempt = self.send_attempt,
    } });
    self.send_attempt += 1;
    if (self.running == null) self.say("The request could not be queued.", .{});
}

fn submit(self: *AccountSecurity, env: Env) void {
    if (self.running != null or !self.isComplete(env)) return;
    if (self.stage == .form and self.kind.?.addsContact()) return self.askMessage(env);
    const auth: ?matrix.uia.UiaAuth = switch (self.stage) {
        .form, .message => null,
        .password => .{ .password = .{ .user = env.user_id, .password = self.current.text(), .session = self.session } },
        .browser => .{ .session_only = .{ .session = self.session.? } },
        .unsupported => unreachable,
    };
    self.failure = null;
    self.running = env.worker.submit(switch (self.kind.?) {
        .password => .{ .change_password = .{ .new_password = self.new_password.text(), .logout_devices = self.sign_out_others, .auth = auth } },
        .deactivation => .{ .deactivate_account = .{ .erase = self.erase, .auth = auth } },
        .email, .phone => .{ .add_contact = .{ .validation = self.validation.?, .code = if (self.stage == .message and self.wantsCode()) trimmed(&self.code) else null, .auth = auth } },
        .removal => .{ .remove_contact = self.removed },
    });
    wipe(&self.code);
    wipe(&self.repeated);
    wipe(&self.current);
    if (self.running == null) self.restart("The request could not be queued.", .{});
}

/// Back to the form, whose passwords have to be filled in anew, or to the message that the server sent.
fn restart(self: *AccountSecurity, comptime format: Text, args: anytype) void {
    self.wipePasswords();
    self.stage = if (self.validation == null) .form else .message;
    self.session = null;
    self.say(format, args);
    if (self.stage == .message) {
        if (self.wantsCode()) self.code.focus();
    } else if (self.kind != .deactivation) self.focusForm();
}

/// True if the action was from the dialog as it is now. Closes it once the server did what was asked.
pub fn complete(self: *AccountSecurity, action: *const Inbox.Action) bool {
    if (self.running == null or self.running != action.id) return false;
    self.running = null;
    switch (action.outcome.?) {
        .done, .deactivated => self.close(),
        .challenge => |challenge| {
            const a = self.arena.allocator();
            // The code goes first.
            self.is_code_taken = true;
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
        .validation => |validation| {
            self.validation = Inbox.Action.clone(self.arena.allocator(), validation) catch return true;
            self.is_code_taken = false;
            self.stage = .message;
            if (self.wantsCode()) self.code.focus();
        },
        .failed => |failure| switch (failure.kind) {
            .contact_in_use => self.restart("An account of this server has it already.", .{}),
            .contact_denied => self.restart("The server does not accept it.", .{}),
            .contact_unproven => {
                self.is_code_taken = false;
                self.restart("It is not confirmed yet. Do what the message says, and then continue.", .{});
            },
            .wrong_code => self.restart("This code is wrong or too old. Enter it again, or ask for another message.", .{}),
            .weak_password => self.restart("The server refused this password because it is too weak. Choose another one.", .{}),
            .rate_limited => if (failure.retry_after_ms) |ms|
                self.restart("Too many requests. Try again in {d} s.", .{std.math.divCeil(u64, ms, 1000) catch unreachable})
            else
                self.restart("Too many requests. Try again later.", .{}),
            .offline => self.restart("You are offline. Try again once the connection is back.", .{}),
            // The server may have done it before the answer got lost.
            .network, .invalid_response => switch (self.kind.?) {
                .password => self.restart("The answer of the server got lost, so your password may be the new one already.", .{}),
                .deactivation => self.restart("The answer of the server got lost, so your account may be deactivated already.", .{}),
                .email, .phone, .removal => self.restart("The answer of the server got lost. Try again.", .{}),
            },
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
        .title = switch (kind) {
            .password => sys.t("Change password"),
            .deactivation => sys.t("Deactivate your account?"),
            .email => sys.t("Add email address"),
            .phone => sys.t("Add phone number"),
            .removal => if (std.mem.eql(u8, self.removed.medium, "email")) sys.t("Remove email address?") else sys.t("Remove phone number?"),
        },
        .busy = is_running,
        .failure = if (self.failure) |text| c.print("{s}", .{text}) else null,
    });
    defer dialog.end();
    var confirmed = false;
    var wants_message = false;
    if (is_running) {
        // Nothing here may change what the next request repeats.
        words(c, sys, sys.t("Waiting for the server…"));
    } else switch (self.stage) {
        .form => confirmed = switch (kind) {
            .password => self.passwordForm(c, sys),
            .deactivation => self.deactivationForm(c, sys, env.user_id),
            .email, .phone => self.contactForm(c, sys),
            .removal => removed: {
                ui.text(c, Contacts.addressOf(c, self.removed.medium, self.removed.address), .{ .size = sys.size(.body), .weight = .semibold, .wrap = true });
                words(c, sys, sys.t("You can no longer use it to get back into your account."));
                break :removed false;
            },
        },
        .message => {
            words(c, sys, sys.fmt(c, "The server sent a message to {s}.", .{design.clip(trimmed(&self.address))}));
            if (self.validation.?.submit_url == null) {
                words(c, sys, sys.t("Follow the link in it, and then continue here."));
            } else if (self.wantsCode()) confirmed = sys.field(c, &self.code, sys.t("Code"), sys.t("Code in the message"), false);
            const row = ui.div(c).row().wFull();
            defer row.end();
            wants_message = ui.button(c, sys.t("Send again"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked;
        },
        .password => {
            words(c, sys, switch (kind) {
                .password => sys.t("The server asks for your current password first."),
                .deactivation => sys.t("The server asks for your password first. Your account ends once it is right."),
                .email, .phone, .removal => sys.t("The server asks for your password first."),
            });
            confirmed = sys.field(c, &self.current, sys.t("Current password"), sys.t("Password of your account"), true);
        },
        .browser => {
            words(c, sys, sys.t("The server asks you to confirm this in the browser. Come back when you are done, and then continue."));
            const row = ui.div(c).row().wFull();
            defer row.end();
            if (ui.button(c, sys.t("Open in browser"), .{ .variant = .secondary, .size = sys.size(.body), .focusable = true }).clicked) {
                self.failure = null;
                if (!MessageText.open_url(self.url)) self.say("The browser could not be opened.", .{});
                c.changed = true;
            }
        },
        .unsupported => words(c, sys, sys.t("This server asks for a step that Zatrix does not support. Use another Matrix client, or the website of your homeserver.")),
    }

    dialog.footer(c, sys);
    if (ui.button(c, if (is_running) sys.t("Close") else sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (self.stage != .unsupported) {
        const text: Text = if (is_running) sys.t("Working…") else if (self.stage == .browser or self.stage == .message) sys.t("Continue") else switch (kind) {
            .password => sys.t("Change password"),
            .deactivation => sys.t("Deactivate account"),
            .email, .phone => if (self.stage == .form) sys.t("Continue") else sys.t("Add"),
            .removal => sys.t("Remove"),
        };
        if (ui.button(c, text, .{ .variant = if (kind == .deactivation or kind == .removal) .danger else .primary, .size = sys.size(.body), .focusable = true, .disabled = is_running or !self.isComplete(env) }).clicked) confirmed = true;
    }
    if (dialog.closed) {
        // It may still wait for its turn, and then it is not sent at all.
        if (self.running) |id| _ = env.worker.cancelAction(env.io, id);
        self.close();
        c.changed = true;
    } else if (wants_message) {
        self.askMessage(env);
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
    if (self.problem()) |text| ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.@"error", .wrap = true });
    _ = design.checkbox(c, sys, sys.t("Sign out other devices"), &self.sign_out_others);
    hint(c, sys, sys.t("Encrypted messages that only they can read are lost. This device stays signed in."));
    return entered;
}

fn contactForm(self: *AccountSecurity, c: *ui.Context, sys: design.System) bool {
    if (self.kind == .email) {
        words(c, sys, sys.t("The server sends a message to it, to see that it is yours."));
        return sys.field(c, &self.address, sys.t("Email address"), "name@example.org", false);
    }
    words(c, sys, sys.t("The server sends a text message to it, to see that it is yours. Your operator may charge you for it."));
    if (sys.field(c, &self.country, sys.t("Country, as two letters"), sys.t("US"), false)) {
        self.address.focus();
        c.changed = true;
    }
    return sys.field(c, &self.address, sys.t("Phone number"), sys.t("Number"), false);
}

fn deactivationForm(self: *AccountSecurity, c: *ui.Context, sys: design.System, user_id: Text) bool {
    {
        const tones = design.toneColors(sys, .danger);
        const box = ui.div(c).row().wFull().p(12).gap(10).rounded(sys.radius).bg(tones.bg).border(tones.border).borderW(1);
        defer box.end();
        design.icon(c, .warning, 16, tones.fg);
        const column = ui.div(c).column().grow().minW(0).gap(4);
        defer column.end();
        ui.text(c, sys.t("This cannot be undone"), .{ .size = sys.size(.body), .weight = .semibold, .color = tones.fg, .wrap = true });
        ui.text(c, sys.t("You leave all rooms and are signed out everywhere. Nobody can sign in with this Matrix ID again, and it is never given to anyone else. Encrypted messages are lost."), .{ .size = sys.size(.label), .color = tones.fg, .wrap = true });
    }
    _ = design.checkbox(c, sys, sys.t("Erase my message history"), &self.erase);
    hint(c, sys, sys.t("People who join your rooms later do not see your messages. Whoever has them already keeps them."));
    hint(c, sys, sys.t("Rooms stay stored on this device, without encryption."));
    ui.text(c, sys.t("To confirm, type your Matrix ID:"), .{ .size = sys.size(.body), .wrap = true });
    ui.text(c, design.clip(user_id), .{ .size = sys.size(.body), .mono = true, .wrap = true });
    return sys.field(c, &self.typed_id, sys.t("Your Matrix ID"), "@name:server", false);
}

/// The part of the account page. Nothing can be clicked that the server may not allow.
pub fn cards(c: *ui.Context, sys: design.System, management: OwnDevices.Management, contacts: *Contacts, is_offline: bool) Asked {
    var asked: Asked = .none;
    if (management != .here) {
        const card = design.sectionCard(c, sys);
        defer card.end();
        _ = sys.anchor(c, "Password");
        ui.text(c, sys.t("Password, email and account"), .{ .size = sys.size(.message), .weight = .semibold });
        switch (management) {
            .here => unreachable,
            .checking => hint(c, sys, if (is_offline) sys.t("You are offline, so nobody can tell how your account is managed.") else sys.t("Asking the server how your account is managed…")),
            .failed => {
                hint(c, sys, sys.t("The server did not say how your account is managed."));
                if (button(c, sys, sys.t("Retry"), .secondary, is_offline)) asked = .retry;
            },
            .browser => {
                hint(c, sys, sys.t("Your server manages your account on its own page. Change your password, your email addresses and phone numbers there, or deactivate your account."));
                const row = ui.div(c).row().wFull().gap(8).wrapRows(6);
                defer row.end();
                if (button(c, sys, sys.t("Manage account in browser"), .secondary, false)) asked = .open_page;
                if (button(c, sys, sys.t("Deactivate in browser"), .danger, false)) asked = .open_deactivation_page;
            },
            .elsewhere => hint(c, sys, sys.t("Your server manages your account on its own page, but does not say where. Look on the website of your homeserver to change your password, your email addresses and phone numbers, or to deactivate your account.")),
        }
        return asked;
    }
    const contact = contacts.view(c, sys, is_offline);
    if (contact != .none) asked = .{ .contact = contact };
    for ([_]struct { Text, Text, Text, Asked, Text }{
        .{ sys.t("Password"), sys.t("Choose a new password for your account."), sys.t("Change password…"), .change_password, "Password" },
        .{ sys.t("Deactivate account"), sys.t("Ends your account for good. This cannot be undone."), sys.t("Deactivate account…"), .deactivate, "Deactivate account" },
    }) |entry| {
        _ = sys.anchor(c, entry[4]);
        ui.key(c, entry[0]);
        const card = design.sectionCard(c, sys);
        defer card.end();
        const row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12).wrapRows(8);
        defer row.end();
        const column = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, entry[0], .{ .size = sys.size(.body), .weight = .semibold });
        hint(c, sys, entry[1]);
        column.end();
        if (button(c, sys, entry[2], if (entry[3] == .deactivate) .danger else .secondary, is_offline)) asked = entry[3];
    }
    return asked;
}

fn button(c: *ui.Context, sys: design.System, text: Text, variant: @FieldType(ui.ButtonOptions, "variant"), is_disabled: bool) bool {
    return ui.button(c, text, .{ .variant = variant, .size = sys.size(.label), .focusable = true, .disabled = is_disabled }).clicked and !is_disabled;
}

fn hint(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
}

fn words(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
}
