const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");

/// The SDK fixture supplies the loopback URL and a disposable password on stdin.
/// Uses an in-memory fake secret store so the probe never touches personal keyrings.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or !std.mem.startsWith(u8, args[1], "http://127.0.0.1:")) return error.ExpectedLoopback;
    var buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var stdin = std.Io.File.stdin().reader(init.io, &.{});
    const len = try stdin.interface.readSliceShort(&buf);
    const password = std.mem.trimEnd(u8, buf[0..len], "\r\n");
    if (password.len == 0 or len == buf.len) return error.InvalidFixture;

    const root = init.environ_map.get("ZATRIX_TEST_ROOT") orelse return error.MissingTestDirectory;
    var fake: desktop.SecretStore.Fake = .{};
    defer fake.deinit();

    var marker: [24]u8 = undefined;
    var saved_device_id: []u8 = &.{};
    defer if (saved_device_id.len > 0) init.gpa.free(saved_device_id);
    var token_copy: []u8 = &.{};
    defer if (token_copy.len > 0) desktop.session_mod.freeSecret(init.gpa, token_copy);
    var refresh_copy: ?[]u8 = null;
    defer if (refresh_copy) |r| desktop.session_mod.freeSecret(init.gpa, r);

    // 1. Rejected password, then remembered sign-in, live room + message, and cache persistence.
    {
        var state: desktop.State = .{ .io = init.io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(init.gpa, .init(&state, desktop.State.view), .{ .width = 800, .height = 600 });
        defer tester.deinit();
        try desktop.settleRequest(&state, &tester);
        state.server.set(args[1]);
        state.user.set("alice");
        state.password.set("synthetic-wrong-password");
        tester.settle(0.2);
        try tester.clickText("Sign in");
        try desktop.settleRequest(&state, &tester);
        if (!tester.hasText("Sign-in rejected. Check your credentials.")) return error.ExpectedRejection;

        state.password.set(password);
        try tester.clickText("Remember this device");
        tester.settle(0.2);
        try tester.clickText("Sign in");
        try desktop.settleRequest(&state, &tester);
        if (!desktop.hasAccount(&tester, "@alice:matrix.test") or state.password.text().len != 0) return error.ExpectedSession;
        if (!state.remembered or !fake.hasSaved(init.io)) return error.ExpectedSavedCredentials;
        try waitFor(&state, &tester, "Synced");

        const matrix = @import("matrix");
        var client = matrix.HttpClient.init(init.gpa, init.io);
        defer client.deinit();
        const session = state.session.?;
        saved_device_id = try init.gpa.dupe(u8, session.device_id orelse return error.MissingDeviceId);
        token_copy = try init.gpa.dupe(u8, session.access_token);
        if (session.refresh_token) |rt| refresh_copy = try init.gpa.dupe(u8, rt);

        const bearer = try std.mem.concat(init.gpa, u8, &.{ "Bearer ", session.access_token });
        defer desktop.session_mod.freeSecret(init.gpa, bearer);
        const url = try std.mem.concat(init.gpa, u8, &.{ session.base_url, "/_matrix/client/v3/createRoom" });
        defer init.gpa.free(url);
        var response = try client.post(init.gpa, url, "{\"name\":\"Probe room\"}", .{
            .content_type = matrix.HttpClient.json_content_type,
            .headers = &.{.{ .name = "authorization", .value = bearer }},
            .credential_policy = .allow_loopback_http,
        });
        defer response.deinit(init.gpa);
        if (response.status != 200) return error.CreateRoomFailed;
        try waitFor(&state, &tester, "Probe room");
        try waitFor(&state, &tester, "No recent messages");
        var doc = try matrix.parseJson(init.gpa, response.body);
        defer doc.deinit();
        const room = doc.value.object.get("room_id") orelse return error.MissingRoom;
        const endpoint = try std.fmt.allocPrint(init.gpa, "{s}/_matrix/client/v3/rooms/{s}/send/m.room.message/probe", .{ session.base_url, room.string });
        defer init.gpa.free(endpoint);
        var http: std.http.Client = .{ .io = init.io, .allocator = init.gpa };
        defer http.deinit();
        var nonce: [12]u8 = undefined;
        init.io.random(&nonce);
        marker = std.fmt.bytesToHex(nonce, .lower);
        const payload = try std.json.Stringify.valueAlloc(init.gpa, .{ .msgtype = "m.text", .body = @as([]const u8, &marker) }, .{});
        defer init.gpa.free(payload);
        const sent = try http.fetch(.{
            .location = .{ .url = endpoint },
            .method = .PUT,
            .payload = payload,
            .redirect_behavior = .not_allowed,
            .headers = .{ .authorization = .{ .override = bearer }, .content_type = .{ .override = "application/json" } },
        });
        if (sent.status != .ok) {
            std.log.err("Probe send returned HTTP {d}", .{@backingInt(sent.status)});
            return error.SendFailed;
        }
        try waitFor(&state, &tester, &marker);
        try @import("synapse_relations.zig").exercise(&state, &tester);
        try @import("synapse_moderation.zig").exercise(&state, &tester);
    }

    // 2. Verify SQLite cache never stores passwords or tokens.
    try assertCacheFreeOfSecrets(init.io, init.gpa, root, password, token_copy, refresh_copy);

    // 3. Reopen Zatrix from scratch: auto-restore via Session.init + whoami with same user & device,
    //    verify cached room + live sync, then sign out and verify saved credentials are cleared.
    {
        var state: desktop.State = .{ .io = init.io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(init.gpa, .init(&state, desktop.State.view), .{ .width = 800, .height = 600 });
        defer tester.deinit();
        try desktop.settleRequest(&state, &tester);
        const restored = state.session orelse return error.ExpectedRestoredSession;
        if (!std.mem.eql(u8, restored.user_id, "@alice:matrix.test")) return error.WrongRestoredUser;
        if (!std.mem.eql(u8, restored.device_id orelse "", saved_device_id)) return error.WrongRestoredDevice;
        try waitFor(&state, &tester, "Probe room");
        try waitFor(&state, &tester, &marker);
        try waitFor(&state, &tester, "Synced");

        try desktop.clickSignOut(&tester);
        try desktop.settleRequest(&state, &tester);
        if (!tester.hasText("Sign in") or state.session != null) return error.ExpectedSignOut;
        if (fake.hasSaved(init.io)) return error.ExpectedCredentialsCleared;
    }

    // 4. Reopen after logout: must stay on sign-in, then verify registration + duplicate username.
    {
        var state: desktop.State = .{ .io = init.io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(init.gpa, .init(&state, desktop.State.view), .{ .width = 800, .height = 600 });
        defer tester.deinit();
        try desktop.settleRequest(&state, &tester);
        if (state.session != null or !tester.hasText("Sign in to Matrix")) return error.ExpectedSignedOutStartup;

        state.server.set(args[1]);
        try tester.clickText("Create account");
        tester.settle(0.2);
        state.user.set("charlie");
        state.password.set(password);
        tester.settle(0.2);
        try tester.clickText("Create account");
        try desktop.settleRequest(&state, &tester);
        if (!desktop.hasAccount(&tester, "@charlie:matrix.test") or state.password.text().len != 0) return error.ExpectedNewAccount;
        if (fake.hasSaved(init.io)) return error.UnexpectedSavedCredentials;
        try desktop.clickSignOut(&tester);
        try desktop.settleRequest(&state, &tester);
        try tester.clickText("Create account");
        tester.settle(0.2);
        state.password.set(password);
        tester.settle(0.2);
        try tester.clickText("Create account");
        try desktop.settleRequest(&state, &tester);
        if (!tester.hasText("That username is already taken.")) return error.ExpectedUsernameConflict;
    }
}

fn assertCacheFreeOfSecrets(io: std.Io, allocator: std.mem.Allocator, root: []const u8, password: []const u8, access_token: []const u8, refresh_token: ?[]const u8) !void {
    const dir_path = try std.fs.path.join(allocator, &.{ root, "zatrix" });
    defer allocator.free(dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    var files: usize = 0;
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        files += 1;
        const bytes = try dir.readFileAlloc(io, entry.name, allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(bytes);
        if (std.mem.find(u8, bytes, password) != null) return error.PasswordLeakedToDisk;
        if (std.mem.find(u8, bytes, access_token) != null) return error.AccessTokenLeakedToDisk;
        if (refresh_token) |rt| if (std.mem.find(u8, bytes, rt) != null) return error.RefreshTokenLeakedToDisk;
    }
    if (files == 0) return error.MissingCacheFile;
}

fn waitFor(state: *desktop.State, tester: *ui.Tester, label: []const u8) !void {
    for (0..600) |_| {
        tester.settle(0.05);
        if (tester.hasText(label)) return;
        if (state.workspace.worker.hasFailed() or state.workspace.reader.failed) return error.SyncFailed;
        try std.Io.sleep(state.io, .fromMilliseconds(50), .awake);
    }
    return error.SyncTimeout;
}
