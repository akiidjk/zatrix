//! A new password and the end of an account, from the settings to the requests, against the loopback
//! homeserver. The passwords are made up.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const SecretStore = @import("SecretStore.zig");
const AccountSecurity = @import("ui/AccountSecurity.zig");
const Contacts = @import("ui/Contacts.zig");
const MessageText = @import("ui/MessageText.zig");
const OwnDevices = @import("ui/OwnDevices.zig");
const Live = @import("devices_test.zig").Live;
const lastBody = @import("moderation_test.zig").lastBody;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const old_password = "synthetic-old-password";
const new_password = "synthetic-new-password";
const password_path = "POST /_matrix/client/v3/account/password";
const deactivate_path = "POST /_matrix/client/v3/account/deactivate";

fn start(live: *Live) !void {
    try live.start();
    live.app.hub.password = old_password;
    show(live);
}

fn show(live: *Live) void {
    live.app.state.workspace.settings.is_open = true;
    live.app.state.workspace.settings.tab = .account;
    live.app.frame();
}

fn typeInto(live: *Live, hint: Text, text: Text) !void {
    try live.click(hint);
    live.app.tester.typeText(text);
    live.app.frame();
}

fn fillPassword(live: *Live, password: Text) !void {
    try typeInto(live, "At least 8 characters are a good idea", password);
    try typeInto(live, "The same password", password);
}

/// The button of the dialog has the words of its title, which comes first.
fn confirm(live: *Live, label: Text) !void {
    var at: ?ui.Rect = null;
    for (live.app.tester.ctx.a11y_items.items) |item| {
        if (item.role == .button and std.mem.eql(u8, item.label, label)) at = live.app.tester.ctx.rects.get(item.id);
    }
    const rect = at orelse return error.MissingButton;
    live.app.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    live.app.frame();
}

fn isIdle(live: *Live) bool {
    return live.app.state.workspace.account_security.running == null;
}

/// Clearing the zeros writes 0xaa over them in a debug build.
fn isWiped(buffer: *const ui.TextBuffer) bool {
    for (buffer.buf.allocatedSlice()) |byte| if (byte != 0 and byte != 0xaa) return false;
    return buffer.text().len == 0;
}

fn expectClosed(security: *AccountSecurity) !void {
    try expect(!security.isOpen() and security.session == null);
    for (security.buffers()) |buffer| try expect(buffer.text().len == 0 and buffer.buf.capacity == 0);
}

test "a new password needs the current one, and signs out the other devices" {
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    const security = &app.state.workspace.account_security;
    try live.click("Change password…");
    // Nothing is sent without two that are the same.
    try confirm(&live, "Change password");
    try typeInto(&live, "At least 8 characters are a good idea", new_password);
    try typeInto(&live, "The same password", "something else");
    try expect(live.has("The passwords are not the same."));
    try confirm(&live, "Change password");
    try expectEqual(0, app.hub.count(password_path));
    security.repeated.set(new_password);
    app.frame();
    try confirm(&live, "Change password");
    try app.waitText("The server asks for your current password first.");
    try expectEqualStrings("{\"new_password\":\"" ++ new_password ++ "\",\"logout_devices\":true}", try lastBody(&app.hub, password_path));
    try expect(isWiped(&security.repeated));

    try typeInto(&live, "Password of your account", "wrong");
    try confirm(&live, "Change password");
    try expect(isWiped(&security.current));
    try app.waitText("Wrong password. Enter it again.");
    app.tester.typeText(old_password);
    app.frame();
    app.tester.key(.enter);
    try app.waitText("Password changed");
    try expectClosed(security);
    try expectEqualStrings(new_password, app.hub.password);
    try expectEqual(1, app.hub.users.count());
    try expect(app.state.session != null and app.hub.users.contains("A"));
    // Neither is anywhere else than in the requests that had to carry it.
    try expectEqual(3, app.hub.count(password_path));
    try expect(!live.has(new_password) and !live.has(old_password));
}

test "a weak password is refused in words, and the other devices can stay" {
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    const security = &app.state.workspace.account_security;
    try live.click("Change password…");
    try fillPassword(&live, "short");
    try live.click("Sign out other devices");
    try confirm(&live, "Change password");
    try app.waitText("The server refused this password because it is too weak. Choose another one.");
    try expect(security.stage == .form and isWiped(&security.new_password) and isWiped(&security.repeated));
    try expect(!security.sign_out_others);

    try fillPassword(&live, new_password);
    try confirm(&live, "Change password");
    try typeInto(&live, "Password of your account", old_password);
    try confirm(&live, "Change password");
    try app.waitText("Password changed");
    try expectEqual(3, app.hub.users.count());
}

test "a password is never sent again after the token was renewed" {
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    const security = &app.state.workspace.account_security;
    app.state.session.?.refresh_token = app.state.session.?.refresh_token orelse try std.heap.c_allocator.dupe(u8, "ref-A");
    try live.click("Change password…");
    try fillPassword(&live, new_password);
    try confirm(&live, "Change password");
    try typeInto(&live, "Password of your account", old_password);
    app.hub.fault = .{ .match = password_path, .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"synthetic\"}" };
    try confirm(&live, "Change password");
    try live.wait(isIdle);
    try expect(app.state.session != null and security.stage == .password);
    try expect(live.has("The server asks for your current password first.") and !live.has("Wrong password. Enter it again."));
    // The last request started over, without the current password.
    try expect(std.mem.find(u8, try lastBody(&app.hub, password_path), old_password) == null);
    try expectEqual(old_password, app.hub.password);
    try typeInto(&live, "Password of your account", old_password);
    try confirm(&live, "Change password");
    try app.waitText("Password changed");
}

var opened: [512]u8 = undefined;
var opened_len: usize = 0;

fn remember(url: Text) bool {
    @memcpy(opened[0..url.len], url);
    opened_len = url.len;
    return true;
}

test "a step in the browser confirms a new password too" {
    const before = MessageText.open_url;
    MessageText.open_url = remember;
    defer MessageText.open_url = before;
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    app.hub.removal_stage = "m.login.sso";
    try live.click("Change password…");
    try fillPassword(&live, new_password);
    try confirm(&live, "Change password");
    try live.click("Open in browser");
    try expect(std.mem.endsWith(u8, opened[0..opened_len], "/_matrix/client/v3/auth/m.login.sso/fallback/web?session=uia"));
    try live.click("Continue");
    try app.waitText("The step in the browser is not finished yet. Finish it there, and then continue.");
    app.hub.browser_done = true;
    try live.click("Continue");
    try app.waitText("Password changed");
    try expect(std.mem.endsWith(u8, try lastBody(&app.hub, password_path), "\"auth\":{\"session\":\"uia\"}}"));
}

test "closing the dialog, an answer that got lost and a sign-out leave no password behind" {
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    const security = &app.state.workspace.account_security;
    try live.click("Change password…");
    try fillPassword(&live, new_password);
    app.escape();
    try expectClosed(security);
    try expect(app.state.workspace.settings.is_open);

    try live.click("Change password…");
    try fillPassword(&live, new_password);
    app.hub.fault = .{ .match = password_path, .status = "200 OK", .body = "[" };
    try confirm(&live, "Change password");
    try app.waitText("The answer of the server got lost, so your password may be the new one already.");
    try expect(isWiped(&security.new_password) and isWiped(&security.repeated) and isWiped(&security.current));

    try fillPassword(&live, new_password);
    app.state.workspace.resetSession(io, &app.tester.ctx);
    try expectClosed(&app.state.workspace.account_security);
}

test "an account ends only after its Matrix ID was typed, and nothing of the session stays" {
    for ([_]struct { unbound: Text, says: Text }{
        .{ .unbound = "success", .says = "Your account is deactivated, and you are signed out." },
        .{ .unbound = "no-support", .says = "Your account is deactivated, and you are signed out. An email address or phone number may still be linked to it on an identity server." },
    }) |case| {
        var keyring: SecretStore.Fake = .{};
        defer keyring.deinit();
        var live: Live = undefined;
        try start(&live);
        defer live.app.deinit();
        const app = &live.app;
        const ws = &app.state.workspace;
        try keyring.seed(io, "synthetic");
        app.state.secret_store = keyring.store();
        app.state.remembered = true;
        app.hub.unbind_result = case.unbound;
        try live.click("Deactivate account…");
        try expect(live.has("This cannot be undone") and !ws.account_security.erase);
        try confirm(&live, "Deactivate account");
        try typeInto(&live, "@name:server", "@alice:other.test");
        try confirm(&live, "Deactivate account");
        try expectEqual(0, app.hub.count(deactivate_path));
        ws.account_security.typed_id.set(alice);
        app.frame();
        const erases = case.unbound.len > "success".len;
        if (erases) try live.click("Erase my message history");
        try confirm(&live, "Deactivate account");
        try app.waitText("The server asks for your password first. Your account ends once it is right.");
        try expectEqualStrings(if (erases) "{\"erase\":true}" else "{\"erase\":false}", try lastBody(&app.hub, deactivate_path));
        try typeInto(&live, "Password of your account", "wrong");
        try confirm(&live, "Deactivate account");
        try app.waitText("Wrong password. Enter it again.");
        try expect(app.state.session != null and keyring.hasSaved(io));
        app.tester.typeText(old_password);
        app.frame();
        try confirm(&live, "Deactivate account");
        try app.waitText(case.says);
        try app.waitText("Sign in");
        try expect(app.state.session == null and !app.state.remembered and !keyring.hasSaved(io));
        try expect(ws.worker.client == null and ws.worker.rooms.items.len == 0 and ws.selected == null);
        try expectClosed(&ws.account_security);
        try expectEqual(0, app.hub.users.count());
        // The token is worth nothing anymore, so nothing uses it.
        try expectEqual(0, app.hub.count("/logout"));
    }
}

test "a server with OAuth 2.0 changes passwords and ends accounts on its own page only" {
    const before = MessageText.open_url;
    MessageText.open_url = remember;
    defer MessageText.open_url = before;
    const metadata =
        \\{{"issuer":"https://account.example/","authorization_endpoint":"https://account.example/authorize","token_endpoint":"https://account.example/token",
        \\"response_types_supported":["code"],"grant_types_supported":["authorization_code","refresh_token"],"code_challenge_methods_supported":["S256"]{s}}}
    ;
    const page = ",\"account_management_uri\":\"https://account.example/account\"";
    const actions = ",\"account_management_actions_supported\":[\"org.matrix.account_deactivate\"]";
    for ([_]struct { more: Text, end: ?Text }{
        .{ .more = page ++ actions, .end = "https://account.example/account?action=org.matrix.account_deactivate" },
        .{ .more = page, .end = "https://account.example/account" },
        .{ .more = "", .end = null },
    }) |case| {
        var live: Live = undefined;
        try live.start();
        defer live.app.deinit();
        const app = &live.app;
        var buffer: [1024]u8 = undefined;
        app.hub.auth_metadata = try std.fmt.bufPrint(&buffer, metadata, .{case.more});
        show(&live);
        if (case.end) |end| {
            try live.click("Manage account in browser");
            try expectEqualStrings("https://account.example/account", opened[0..opened_len]);
            try live.click("Deactivate in browser");
            try expectEqualStrings(end, opened[0..opened_len]);
        } else {
            try app.waitText("Your server manages your account on its own page, but does not say where. Look on the website of your homeserver to change your password, your email addresses and phone numbers, or to deactivate your account.");
            try expect(!live.has("Deactivate in browser") and !live.has("Manage account in browser"));
        }
        for ([_]Text{ "Change password…", "Deactivate account…", "Add email address…", "Add phone number…" }) |label| try expect(!live.has(label));
        try expectEqual(0, app.hub.count("/account/password") + app.hub.count("/account/deactivate") + app.hub.count("/account/3pid"));
    }
}

test "how the account is managed is asked once, and again only if that failed" {
    var live: Live = undefined;
    try live.start();
    defer live.app.deinit();
    const app = &live.app;
    const asks = "GET /_matrix/client/v1/auth_metadata";
    const before = app.hub.count(asks);
    app.hub.fault = .{ .match = asks, .status = "500 Internal Server Error", .count = 100 };
    show(&live);
    try app.waitText("The server did not say how your account is managed.");
    try expect(!live.has("Change password…") and !live.has("Deactivate account…"));
    app.hub.fault = null;
    const failed = app.hub.count(asks);
    try expect(failed > before);
    try live.click("Retry");
    try app.waitText("Change password…");
    app.state.workspace.settings.tab = .devices;
    app.frame();
    try app.waitText("Other devices (2)");
    show(&live);
    try expect(live.has("Change password…"));
    try expectEqual(failed + 1, app.hub.count(asks));
}

const Stage = struct {
    preset: usize = 0,
    management: ?OwnDevices.Management = null,
    worker: Inbox.Worker = .{},
    security: AccountSecurity = .{},
    contacts: Contacts = .{},
    asked: AccountSecurity.Asked = .none,
    tester: ui.Tester = undefined,

    fn draw(self: *Stage, c: *ui.Context) void {
        const sys = design.presets[self.preset];
        sys.apply(c);
        const root = ui.div(c).column().sizeFull().scrollY().p(14).gap(20).bg(c.theme.background);
        defer root.end();
        if (self.management) |management| {
            const asked = AccountSecurity.cards(c, sys, management, &self.contacts, false);
            if (asked != .none) self.asked = asked;
        }
        if (self.security.isOpen()) self.security.view(c, sys, .{ .io = io, .worker = &self.worker, .user_id = alice });
    }

    fn fit(self: *Stage, texts: []const Text) !void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.2);
        for (texts) |text| {
            const rect = self.tester.findText(text) orelse {
                std.debug.print("missing: {s}\n", .{text});
                return error.MissingText;
            };
            if (rect.x < 0 or rect.x + rect.w > self.tester.ctx.size.w) {
                std.debug.print("cut off: {s} at {any}\n", .{ text, rect });
                return error.CutOff;
            }
        }
    }
};

test "each step fits in every preset and width, and only a legacy account has the buttons" {
    var s: Stage = .{};
    try s.tester.init(std.testing.allocator, .init(&s, Stage.draw), .{ .width = 1100, .height = 900 });
    defer s.tester.deinit();
    defer s.security.deinit();
    for (0..design.presets.len) |preset| for ([_][2]f32{ .{ 1100, 900 }, .{ 700, 900 }, .{ 375, 760 } }) |size| {
        s.preset = preset;
        s.tester.resize(size[0], size[1]);
        s.management = .here;
        try s.fit(&.{ "Password", "Change password…", "Deactivate account", "Deactivate account…", "Add email address…", "Add phone number…" });
        s.management = .browser;
        try s.fit(&.{ "Manage account in browser", "Deactivate in browser" });
        s.management = .failed;
        try s.fit(&.{"Retry"});
        s.management = .checking;
        try s.fit(&.{"Asking the server how your account is managed…"});
        for ([_]Text{ "Change password…", "Deactivate account…", "Deactivate in browser", "Retry" }) |label| try expect(!s.tester.hasText(label));
        s.management = null;

        s.security.open(.password);
        try s.fit(&.{ "New password", "New password again", "Sign out other devices", "Cancel", "Change password" });
        s.security.stage = .password;
        try s.fit(&.{ "Current password", "Cancel" });
        s.security.stage = .browser;
        try s.fit(&.{ "Open in browser", "Continue" });
        s.security.stage = .unsupported;
        try s.fit(&.{"This server asks for a step that Zatrix does not support. Use another Matrix client, or the website of your homeserver."});
        s.security.open(.deactivation);
        try s.fit(&.{ "Deactivate your account?", "This cannot be undone", "Erase my message history", alice, "Your Matrix ID", "Cancel", "Deactivate account" });
        s.security.open(.phone);
        try s.fit(&.{ "Add phone number", "Country, as two letters", "Phone number", "Continue" });
        s.security.address.set("+39 333 0000000");
        s.security.validation = .{ .client_secret = "s", .sid = "s", .submit_url = "https://matrix.test/submit" };
        s.security.stage = .message;
        try s.fit(&.{ "The server sent a message to +39 333 0000000.", "Code", "Send again", "Continue" });
        s.security.openRemoval("msisdn", "393330000000");
        try s.fit(&.{ "Remove phone number?", "+393330000000", "Remove" });
        s.security.close();
    };
}

const add_path = "POST /_matrix/client/v3/account/3pid/add";
const email_path = "POST /_matrix/client/v3/account/3pid/email/requestToken";
const phone_path = "POST /_matrix/client/v3/account/3pid/msisdn/requestToken";
const email = "alice@example.org";

/// The user follows the link of the message.
fn prove(live: *Live) void {
    const hub = &live.app.hub;
    hub.mutex.lockUncancelable(io);
    defer hub.mutex.unlock(io);
    hub.unproven.?.proven = true;
}

test "an email address is added once its link was followed and the password is right, and removed again" {
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    const security = &app.state.workspace.account_security;
    try app.waitText("There are none yet.");
    try live.click("Add email address…");
    try typeInto(&live, "name@example.org", "alice");
    try confirm(&live, "Continue");
    try expectEqual(0, app.hub.count(email_path));
    security.address.focus();
    app.frame();
    app.tester.typeText("@example.org");
    app.frame();
    app.tester.key(.enter);
    try app.waitText("The server sent a message to alice@example.org.");
    const first = try lastBody(&app.hub, email_path);
    try expect(std.mem.find(u8, first, "\"email\":\"" ++ email ++ "\",\"send_attempt\":1") != null);

    // Too early. The server has no reason to believe it.
    try confirm(&live, "Continue");
    try typeInto(&live, "Password of your account", old_password);
    try confirm(&live, "Add");
    try app.waitText("It is not confirmed yet. Do what the message says, and then continue.");
    try expect(isWiped(&security.current));
    try live.click("Send again");
    try live.wait(isIdle);
    const again = try lastBody(&app.hub, email_path);
    try expect(std.mem.find(u8, again, "\"send_attempt\":2") != null);
    // The same attempt, or the link of the first message would be worth nothing.
    try expectEqualStrings(first[0..std.mem.find(u8, first, "\"email\"").?], again[0..std.mem.find(u8, again, "\"email\"").?]);

    prove(&live);
    app.frame();
    try confirm(&live, "Continue");
    try app.waitText("The server asks for your password first.");
    try typeInto(&live, "Password of your account", "wrong");
    try confirm(&live, "Add");
    try app.waitText("Wrong password. Enter it again.");
    app.tester.typeText(old_password);
    app.frame();
    try confirm(&live, "Add");
    try app.waitText("Added to your account");
    try expectClosed(security);
    try app.waitText(email);
    try expect(app.hub.contacts.contains(email));

    try live.click("Remove…");
    try expect(live.has("Remove email address?"));
    try confirm(&live, "Remove");
    try app.waitText("There are none yet.");
    try expectEqualStrings("{\"medium\":\"email\",\"address\":\"" ++ email ++ "\"}", try lastBody(&app.hub, "POST /_matrix/client/v3/account/3pid/delete"));
}

test "a phone number needs the code of its message, which goes out once and without the access token" {
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    const security = &app.state.workspace.account_security;
    app.hub.removal_stage = "m.login.dummy";
    try live.click("Add phone number…");
    try typeInto(&live, "Number", "333 not a number");
    security.country.set("it");
    app.frame();
    try confirm(&live, "Continue");
    try expectEqual(0, app.hub.count(phone_path));
    security.address.set("3330000000");
    app.frame();
    try confirm(&live, "Continue");
    try app.waitText("The server sent a message to 3330000000.");
    try expect(std.mem.find(u8, try lastBody(&app.hub, phone_path), "\"country\":\"IT\",\"phone_number\":\"3330000000\"") != null);
    try confirm(&live, "Continue");
    try expectEqual(0, app.hub.count("/sms/submit"));

    try typeInto(&live, "Code in the message", "000000");
    try confirm(&live, "Continue");
    try app.waitText("This code is wrong or too old. Enter it again, or ask for another message.");
    try expect(isWiped(&security.code));
    try expectEqual(0, app.hub.count(add_path));
    app.tester.typeText("123456");
    app.frame();
    app.tester.key(.enter);
    try app.waitText("Added to your account");
    try app.waitText("+393330000000");
    try expectEqual(2, app.hub.count("/sms/submit"));
    try expectClosed(security);
}

test "an address of another account is refused in words, and closing the dialog forgets the attempt" {
    var live: Live = undefined;
    try start(&live);
    defer live.app.deinit();
    const app = &live.app;
    const security = &app.state.workspace.account_security;
    try app.hub.contacts.put(app.hub.arena.allocator(), email, "email");
    try live.click("Add email address…");
    try typeInto(&live, "name@example.org", email);
    try confirm(&live, "Continue");
    try app.waitText("An account of this server has it already.");
    try expect(security.stage == .form and app.state.session != null);
    app.hub.contacts.clearRetainingCapacity();
    try confirm(&live, "Continue");
    try app.waitText("The server sent a message to " ++ email ++ ".");
    app.escape();
    try expectClosed(security);
    try expect(security.validation == null);
}
