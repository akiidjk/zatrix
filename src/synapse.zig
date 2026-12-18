const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");

/// The SDK fixture supplies the loopback URL and a disposable password on stdin.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or !std.mem.startsWith(u8, args[1], "http://127.0.0.1:")) return error.ExpectedLoopback;
    var buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var stdin = std.Io.File.stdin().reader(init.io, &.{});
    const len = try stdin.interface.readSliceShort(&buf);
    const password = std.mem.trimEnd(u8, buf[0..len], "\r\n");
    if (password.len == 0 or len == buf.len) return error.InvalidFixture;

    var state: desktop.State = .{ .io = init.io, .data_root = init.environ_map.get("ZATRIX_TEST_ROOT") orelse return error.MissingTestDirectory };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(init.gpa, .init(&state, desktop.State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    state.server.set(args[1]);
    state.user.set("alice");
    state.password.set("synthetic-wrong-password");
    tester.settle(0.2);
    try tester.clickText("Sign in");
    try desktop.settleRequest(&state, &tester);
    if (!tester.hasText("Sign-in rejected. Check your credentials.")) return error.ExpectedRejection;

    state.password.set(password);
    tester.settle(0.2);
    try tester.clickText("Sign in");
    try desktop.settleRequest(&state, &tester);
    if (!tester.hasText("@alice:matrix.test") or state.password.text().len != 0) return error.ExpectedSession;
    try waitFor(&state, &tester, "Synced");
    const matrix = @import("matrix");
    var client = matrix.HttpClient.init(init.gpa, init.io);
    defer client.deinit();
    const session = state.session.?;
    const bearer = try std.mem.concat(init.gpa, u8, &.{ "Bearer ", session.access_token });
    defer {
        std.crypto.secureZero(u8, bearer);
        init.gpa.free(bearer);
    }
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
    const marker = std.fmt.bytesToHex(nonce, .lower);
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
    state.workspace.deinit(init.io);
    try waitFor(&state, &tester, &marker);
    try tester.clickText("Sign out");
    try desktop.settleRequest(&state, &tester);
    if (!tester.hasText("Sign in") or state.session != null) return error.ExpectedSignOut;

    try tester.clickText("Create account");
    tester.settle(0.2);
    state.user.set("charlie");
    state.password.set(password);
    tester.settle(0.2);
    try tester.clickText("Create account");
    try desktop.settleRequest(&state, &tester);
    if (!tester.hasText("@charlie:matrix.test") or state.password.text().len != 0) return error.ExpectedNewAccount;
    try tester.clickText("Sign out");
    try desktop.settleRequest(&state, &tester);
    try tester.clickText("Create account");
    tester.settle(0.2);
    state.password.set(password);
    tester.settle(0.2);
    try tester.clickText("Create account");
    try desktop.settleRequest(&state, &tester);
    if (!tester.hasText("That username is already taken.")) return error.ExpectedUsernameConflict;
}

fn waitFor(state: *desktop.State, tester: *ui.Tester, label: []const u8) !void {
    for (0..600) |_| {
        tester.settle(0.05);
        if (tester.hasText(label)) return;
        if (state.workspace.worker.failed or state.workspace.reader.failed) return error.SyncFailed;
        try std.Io.sleep(state.io, .fromMilliseconds(50), .awake);
    }
    return error.SyncTimeout;
}
