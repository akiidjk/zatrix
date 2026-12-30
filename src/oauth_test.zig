//! Sign-in through the browser: OAuth 2.0 and the legacy SSO, and how such a session is refreshed,
//! restored and ended. The browser is a function that remembers the address, and `Setup.visit`, which
//! goes back to Zatrix as a browser would.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const desktop = @import("main.zig");
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const MessageText = @import("ui/MessageText.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const lastBody = @import("moderation_test.zig").lastBody;
const formValue = TestHomeserver.formValue;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const waiting = "Waiting for sign-in in your browser…";
const sso_only = "[{\"type\":\"m.login.sso\",\"identity_providers\":[{\"id\":\"oidc-forge\",\"name\":\"Forge\"},{\"id\":\"oidc-long\",\"name\":\"An identity provider with a name that is longer than the window is wide\"}]},{\"type\":\"m.login.token\"}]";

var opened: [2048]u8 = undefined;
var opened_len: usize = 0;
var opened_count: usize = 0;
var has_browser = true;

fn remember(url: Text) bool {
    opened_count += 1;
    if (!has_browser) return false;
    @memcpy(opened[0..url.len], url);
    opened_len = url.len;
    return true;
}

const Setup = struct {
    hub: TestHomeserver,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    keyring: SecretStore.Fake,
    before: @TypeOf(MessageText.open_url),
    state: desktop.State,
    tester: ui.Tester,

    fn start(self: *Setup) !void {
        try self.hub.start(&.{.{ .id = "!room:matrix.test", .encrypted = false, .members = &.{alice} }});
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.keyring = .{};
        self.before = MessageText.open_url;
        MessageText.open_url = remember;
        opened_count = 0;
        opened_len = 0;
        has_browser = true;
        try self.launch();
        var url: [64]u8 = undefined;
        self.state.server.set(try self.hub.server.baseUrl(&url));
        self.frame();
    }

    fn deinit(self: *Setup) void {
        self.quit();
        MessageText.open_url = self.before;
        self.keyring.deinit();
        self.hub.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn launch(self: *Setup) !void {
        self.state = .{ .io = io, .data_root = self.root, .secret_store = self.keyring.store() };
        try self.tester.init(std.testing.allocator, self.state.uiView(), .{ .width = 1040, .height = 900 });
        try desktop.settleRequest(&self.state, &self.tester);
    }

    fn quit(self: *Setup) void {
        self.tester.deinit();
        self.state.deinit();
    }

    fn frame(self: *Setup) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.1);
    }

    fn click(self: *Setup, label: Text) !void {
        self.tester.clickText(label) catch |err| {
            std.debug.print("missing: {s}\n", .{label});
            return err;
        };
        self.frame();
    }

    fn wait(self: *Setup, text: Text) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (self.tester.hasText(text)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("missing text: {s}, message: {?s}\n", .{ text, self.state.message });
        return error.TextTimeout;
    }

    fn param(self: *Setup, name: Text) !Text {
        const url = opened[0..opened_len];
        return formValue(self.hub.arena.allocator(), url[std.mem.findScalar(u8, url, '?').? + 1 ..], name);
    }

    /// Allows the request in the browser. Returns the device that Zatrix asked for.
    fn allow(self: *Setup) !Text {
        const scope = try self.param("scope");
        const prefix = "urn:matrix:client:api:* urn:matrix:client:device:";
        try expect(std.mem.startsWith(u8, scope, prefix));
        const device = scope[prefix.len..];
        try expectEqualStrings("S256", try self.param("code_challenge_method"));
        const challenge = try self.param("code_challenge");
        const redirect_uri = try self.param("redirect_uri");
        self.hub.mutex.lockUncancelable(io);
        defer self.hub.mutex.unlock(io);
        try self.hub.register(alice, device);
        self.hub.grant = .{ .code = "synthetic-code", .challenge = challenge, .redirect_uri = redirect_uri, .device = device };
        return device;
    }

    /// Follows the redirect of the server, with this query.
    fn visit(self: *Setup, redirect_uri: Text, comptime format: Text, args: anytype) !void {
        const url = try std.fmt.allocPrint(self.hub.arena.allocator(), "{s}?" ++ format, .{redirect_uri} ++ args);
        var client = matrix.HttpClient.init(gpa, io);
        defer client.deinit();
        var response = try client.get(gpa, url, .{});
        defer response.deinit(gpa);
        try expectEqual(200, response.status);
        try expect(std.mem.find(u8, response.body, "close this tab") != null);
    }

    fn signIn(self: *Setup) !Text {
        try self.click("Continue in browser");
        try self.wait(waiting);
        const device = try self.allow();
        try self.visit(try self.param("redirect_uri"), "code=synthetic-code&state={s}&iss={s}/", .{ try self.param("state"), self.state.serverText() });
        try desktop.settleRequest(&self.state, &self.tester);
        if (self.state.session == null) std.debug.print("not signed in: {?s}\n", .{self.state.message});
        try expectEqualStrings(alice, (self.state.session orelse return error.NotSignedIn).user_id);
        return device;
    }

    fn saved(self: *Setup) !struct { session: matrix.auth.Session, oauth: ?session_mod.OAuth } {
        const payload = (try self.keyring.readCopyAlloc(io, gpa)) orelse return error.NothingSaved;
        defer session_mod.freeSecret(gpa, payload);
        return .{ .session = try session_mod.decode(gpa, payload), .oauth = try session_mod.decodeOAuth(gpa, payload) };
    }

    fn expectSaved(self: *Setup, device: Text, refresh_token: Text) !void {
        var record = try self.saved();
        defer record.session.deinit(gpa);
        const oauth = record.oauth orelse return error.NoOAuth;
        defer oauth.deinit(gpa);
        try expectEqualStrings(device, record.session.device_id.?);
        try expectEqualStrings(refresh_token, record.session.refresh_token.?);
        try expectEqualStrings("synthetic-client", oauth.client_id);
        try expect(std.mem.endsWith(u8, oauth.token_endpoint, "/oauth/token"));
        try expect(std.mem.endsWith(u8, oauth.revocation_endpoint.?, "/oauth/revoke"));
    }
};

const expired: Text = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"synthetic\"}";

test "OAuth 2.0 signs in through the browser, survives a restart with an expired token, and is revoked at the end" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    try s.hub.enableOAuth();
    const a = s.hub.arena.allocator();
    try s.click("Remember this device");
    const device = try s.signIn();
    try expectEqual(1, opened_count);
    try expect(s.state.remembered);
    try expectEqualStrings(device, s.state.session.?.device_id.?);
    try expectEqual(3600 * 1000, s.state.session.?.expires_in_ms.?);
    try s.expectSaved(device, try std.fmt.allocPrint(a, "ref-{s}-1", .{device}));
    // The SDK registers loopback addresses without a port, and the address of the attempt is gone.
    try expect(std.mem.find(u8, try lastBody(&s.hub, "POST /oauth/register"), "\"redirect_uris\":[\"http://127.0.0.1/callback\"]") != null);
    try expectEqual(0, s.state.handoff.url.len);
    try s.wait("!room:matrix.test");

    s.quit();
    s.hub.fault = .{ .match = "account/whoami", .status = "401 Unauthorized", .body = expired };
    try s.launch();
    for (0..4000) |_| {
        // With no job on the files of the cache, which are read below.
        if (s.state.session_verified and s.state.workspace.worker.isSyncWaiting() and s.state.workspace.reader.job == null) break;
        s.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expect(s.state.session_verified);
    const refresh_token = try std.fmt.allocPrint(a, "ref-{s}-2", .{device});
    try expectEqualStrings(refresh_token, s.state.session.?.refresh_token.?);
    try s.expectSaved(device, refresh_token);
    try expectEqual(0, s.hub.count("/v3/refresh"));

    try desktop.expectNoSecretsInDir(io, s.root, &.{ "synthetic-code", refresh_token });
    try desktop.clickSignOut(&s.tester);
    try desktop.settleRequest(&s.state, &s.tester);
    try expect(s.state.session == null and s.state.oauth == null);
    try expect(!s.keyring.hasSaved(io));
    const revoked = try lastBody(&s.hub, "POST /oauth/revoke");
    try expectEqualStrings(refresh_token, try formValue(a, revoked, "token"));
    try expectEqualStrings("synthetic-client", try formValue(a, revoked, "client_id"));
    try expectEqual(0, s.hub.count("/logout"));
}

test "a session of OAuth 2.0 that is not remembered refreshes while it runs, and ends when the server says so" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    try s.hub.enableOAuth();
    const device = try s.signIn();
    try expect(!s.keyring.hasSaved(io));
    try s.wait("!room:matrix.test");
    const a = s.hub.arena.allocator();
    {
        s.hub.mutex.lockUncancelable(io);
        defer s.hub.mutex.unlock(io);
        s.hub.fault = .{ .match = "/sync", .status = "401 Unauthorized", .body = expired };
    }
    for (0..4000) |_| {
        s.tester.settle(0.05);
        if (s.hub.count("POST /oauth/token") == 2) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NoRefresh;
    try expectEqualStrings(try std.fmt.allocPrint(a, "ref-{s}-1", .{device}), try formValue(a, try lastBody(&s.hub, "POST /oauth/token"), "refresh_token"));
    try expectEqual(0, s.hub.count("/v3/refresh"));
    {
        s.hub.mutex.lockUncancelable(io);
        defer s.hub.mutex.unlock(io);
        // Now the refresh token is no longer the latest one.
        s.hub.rotation += 1;
        s.hub.fault = .{ .match = "/sync", .status = "401 Unauthorized", .body = expired, .count = 100 };
    }
    try s.wait(session_mod.invalid_session_message);
    try expect(s.state.session == null and s.state.oauth == null);
}

test "a sign-out that cannot revoke keeps the session and offers to end it on this device" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    try s.hub.enableOAuth();
    try s.click("Remember this device");
    _ = try s.signIn();
    s.hub.mutex.lockUncancelable(io);
    s.hub.fault = .{ .match = "/oauth/revoke", .status = "503 Service Unavailable" };
    s.hub.mutex.unlock(io);
    try desktop.clickSignOut(&s.tester);
    try desktop.settleRequest(&s.state, &s.tester);
    try expect(s.state.session != null and s.state.oauth != null);
    try expect(s.keyring.hasSaved(io));
    try expect(s.tester.hasText("Sign out on this device"));
}

test "an answer that declines, or that belongs to another attempt, signs nobody in" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    try s.hub.enableOAuth();
    const mismatched = "The answer from the browser did not belong to this sign-in. Try again.";
    for ([_]struct { query: Text, has_state: bool, message: Text }{
        .{ .query = "error=access_denied", .has_state = true, .message = "The sign-in was declined in the browser." },
        .{ .query = "error=server_error&error_description=synthetic+text", .has_state = true, .message = "The server refused the sign-in. Try again." },
        .{ .query = "code=synthetic-code&state=wrong", .has_state = false, .message = mismatched },
        .{ .query = "code=synthetic-code", .has_state = false, .message = mismatched },
        .{ .query = "code=synthetic-code&iss=https%3A%2F%2Fevil.example%2F", .has_state = true, .message = mismatched },
        .{ .query = "code=another-code", .has_state = true, .message = "The server did not finish the sign-in. Try again." },
    }) |case| {
        const asked = s.hub.count("POST /oauth/token");
        try s.click("Continue in browser");
        try s.wait(waiting);
        _ = try s.allow();
        const redirect_uri = try s.param("redirect_uri");
        if (case.has_state) {
            try s.visit(redirect_uri, "{s}&state={s}", .{ case.query, try s.param("state") });
        } else try s.visit(redirect_uri, "{s}", .{case.query});
        try s.wait(case.message);
        try expect(s.state.session == null);
        try expectEqual(@intFromBool(std.mem.find(u8, case.query, "another") != null), s.hub.count("POST /oauth/token") - asked);
    }
}

test "a device of another name is refused, and its tokens are revoked" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    try s.hub.enableOAuth();
    try s.click("Continue in browser");
    try s.wait(waiting);
    _ = try s.allow();
    try s.hub.register(alice, "OTHER");
    s.hub.grant.?.device = "OTHER";
    try s.visit(try s.param("redirect_uri"), "code=synthetic-code&state={s}", .{try s.param("state")});
    try s.wait("The server signed in another device than this one. Try again.");
    try expect(s.state.session == null);
    try expectEqual(1, s.hub.count("POST /oauth/revoke"));
}

test "the wait for the browser can be canceled and the browser opened again, also by keyboard" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    try s.hub.enableOAuth();
    has_browser = false;
    try s.click("Continue in browser");
    try s.wait("The browser could not be opened.");
    has_browser = true;
    try s.click("Open browser again");
    try expect(s.tester.hasText(waiting) and !s.tester.hasText("The browser could not be opened."));
    try expectEqual(2, opened_count);
    const redirect_uri = try s.param("redirect_uri");
    // From the button of the last click to the next one.
    s.tester.key(.tab);
    s.tester.key(.enter);
    s.frame();
    try expect(s.state.pending == null and s.state.message == null);
    try expect(s.tester.hasText("Continue in browser"));
    // The port is closed by now.
    if (s.visit(redirect_uri, "code=late", .{})) |_| return error.StillListening else |_| {}
    // Closing the window while it waits ends the attempt too, in `deinit`.
    try s.click("Continue in browser");
    try s.wait(waiting);
}

test "a server that refuses to register apps, or has no sign-in in the browser, says so" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    try s.click("Continue in browser");
    try s.wait("This server has no sign-in in the browser. Use your password.");
    try s.hub.enableOAuth();
    s.hub.fault = .{ .match = "/oauth/register", .status = "400 Bad Request", .body = "{\"error\":\"invalid_client_metadata\"}" };
    try s.click("Continue in browser");
    try s.wait("The server did not accept Zatrix as an app.");
    try expectEqual(0, opened_count);
}

test "legacy SSO offers the identity providers, signs in with the token, and hides a password that the server does not take" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    s.hub.login_flows = sso_only;
    try s.hub.register(alice, "SSODEV");
    s.state.user.set("alice");
    s.state.password.set("synthetic");
    s.frame();
    // A password for a server without one leads to its other ways too.
    try s.click("Sign in");
    try s.wait("Sign in with SSO");
    try expect(!s.tester.hasText("Password") and !s.tester.hasText("Sign in"));
    try s.hub.expectNeverReceived("synthetic");
    // They belong to that server only.
    const server = try s.hub.arena.allocator().dupe(u8, s.state.serverText());
    s.state.server.set("https://matrix.example.org");
    s.frame();
    try expect(s.tester.hasText("Password") and !s.tester.hasText("Sign in with SSO"));
    s.state.server.set(server);
    s.frame();

    try s.click("Continue with Forge");
    try s.wait(waiting);
    const url = opened[0..opened_len];
    try expect(std.mem.startsWith(u8, url[server.len..], "/_matrix/client/v3/login/sso/redirect/oidc-forge?redirectUrl="));
    const redirect_uri = try s.param("redirectUrl");
    // Without the secret part of the path, a page that guessed the port gets nowhere.
    const guessed = redirect_uri[0..std.mem.findScalarLast(u8, redirect_uri, '/').?];
    try std.testing.expectError(error.TestExpectedEqual, expectVisit(&s, guessed));
    try expect(s.tester.hasText(waiting) and s.state.pending != null);
    try s.visit(redirect_uri, "loginToken=synthetic-token", .{});
    try desktop.settleRequest(&s.state, &s.tester);
    try expectEqualStrings("SSODEV", s.state.session.?.device_id.?);
    try expect(s.state.oauth == null);
    const body = try lastBody(&s.hub, "POST /_matrix/client/v3/login");
    try expect(std.mem.find(u8, body, "\"type\":\"m.login.token\"") != null and std.mem.find(u8, body, "\"synthetic-token\"") != null);
    try s.wait("!room:matrix.test");
}

/// Quiet about the difference, unlike `visit`.
fn expectVisit(s: *Setup, redirect_uri: Text) !void {
    var client = matrix.HttpClient.init(gpa, io);
    defer client.deinit();
    const url = try std.fmt.allocPrint(s.hub.arena.allocator(), "{s}?loginToken=evil", .{redirect_uri});
    var response = try client.get(gpa, url, .{});
    defer response.deinit(gpa);
    if (response.status != 200) return error.TestExpectedEqual;
}

test "saved sessions from before OAuth 2.0 still load, and the encryption passphrase keeps the new fields" {
    const a = std.testing.allocator;
    const legacy =
        \\{"v":1,"base_url":"https://matrix.example.org","user_id":"@a:e.org","device_id":"D1","access_token":"tok","refresh_token":"ref","crypto_passphrase":"synthetic"}
    ;
    var session = try session_mod.decode(a, legacy);
    defer session.deinit(a);
    try expectEqualStrings("ref", session.refresh_token.?);
    try expectEqual(null, try session_mod.decodeOAuth(a, legacy));

    var keyring: SecretStore.Fake = .{ .allocator = a };
    defer keyring.deinit();
    try session_mod.save(keyring.store(), io, a, &session, .{ .client_id = "c", .token_endpoint = "https://id.example.org/token" });
    const first = try session_mod.cryptoPassphrase(keyring.store(), io, a, &session);
    defer session_mod.freeSecret(a, first);
    try session_mod.saveRotated(keyring.store(), io, a, &session);
    const second = try session_mod.cryptoPassphrase(keyring.store(), io, a, &session);
    defer session_mod.freeSecret(a, second);
    try expectEqualStrings(first, second);
    const payload = (try keyring.readCopyAlloc(io, a)).?;
    defer session_mod.freeSecret(a, payload);
    const oauth = (try session_mod.decodeOAuth(a, payload)).?;
    defer oauth.deinit(a);
    try expectEqualStrings("https://id.example.org/token", oauth.token_endpoint);
    try expectEqual(null, oauth.revocation_endpoint);

    // A later sign-in of the legacy API drops them.
    try session_mod.save(keyring.store(), io, a, &session, null);
    const replaced = (try keyring.readCopyAlloc(io, a)).?;
    defer session_mod.freeSecret(a, replaced);
    try expectEqual(null, try session_mod.decodeOAuth(a, replaced));
}

test "the choices and the wait fit in every preset and width" {
    var s: Setup = undefined;
    try s.start();
    defer s.deinit();
    s.hub.login_flows = sso_only;
    const sizes = [_][2]f32{ .{ 1100, 900 }, .{ 700, 900 }, .{ 375, 760 } };
    for ([_][]const Text{
        &.{ "Homeserver", "Password", "Sign in", "Continue in browser" },
        &.{ "Homeserver", "Sign in with SSO", "Continue with Forge" },
        &.{ waiting, "Open browser again", "Cancel" },
    }, 0..) |texts, page| {
        if (page > 0) try s.click(if (page == 1) "Continue in browser" else "Sign in with SSO");
        try s.wait(texts[1]);
        for (0..design.presets.len) |preset| for (sizes) |size| {
            s.state.gallery.preset = preset;
            s.tester.resize(size[0], size[1]);
            s.frame();
            for (s.tester.ctx.nodes.items) |node| if (node.content == .text and node.rect.w > 0) {
                if (node.rect.x < 0 or node.rect.x + node.rect.w > size[0] + 0.5) {
                    std.debug.print("cut off at {d}: {s}\n", .{ size[0], node.content.text.str });
                    return error.TextOutsideWindow;
                }
            };
            for (texts) |text| try expect(s.tester.hasText(text));
        };
    }
}
