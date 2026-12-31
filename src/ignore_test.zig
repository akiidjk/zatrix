//! Ignored users, in the window against the loopback homeserver. The test server keeps sending what
//! they write, as a real one did before it knew, so what is hidden here is hidden by this device.
const std = @import("std");
const Inbox = @import("Inbox.zig");
const moderation_test = @import("moderation_test.zig");
const App = moderation_test.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const room = "!room:matrix.test";
const list_path = "user/%40alice%3Amatrix.test/account_data/m.ignored_user_list";
const put = "PUT /_matrix/client/v3/" ++ list_path;

fn wait(app: *App, comptime ready: fn (*App) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (ready(app)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn ignoredCount(app: *App) usize {
    return app.state.workspace.worker.rooms.ignored.len;
}

fn isHidden(app: *App) bool {
    for (app.state.workspace.reader.messages.items) |m| if (std.mem.eql(u8, m.sender, bob)) return false;
    return ignoredCount(app) == 2;
}

fn setIgnored(app: *App, content: Text) !void {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const a = app.hub.arena.allocator();
    try app.hub.account_data.put(a, list_path, try std.json.parseFromSliceLeaky(std.json.Value, a, content, .{}));
}

test "ignoring from the card hides messages, reactions, replies and invites, and the settings end it" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    ws.side_panel_open = false;
    // Of another client. Neither the user nor the unknown fields may get lost.
    try setIgnored(&app, "{\"ignored_users\":{\"@eve:matrix.test\":{\"org.example\":1}},\"org.example\":true}");
    try app.hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"from carol\"}");
    try app.hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"an answer\",\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$event0\"}}}");
    try app.hub.receive(room, bob, "m.reaction", "{\"m.relates_to\":{\"rel_type\":\"m.annotation\",\"event_id\":\"$event1\",\"key\":\"👍\"}}");
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.invites.append(app.hub.arena.allocator(), .{ .room = "!lure:matrix.test", .sender = bob, .user = alice });
    }
    try app.waitText("an answer");
    try app.waitText("Accept");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.reader.messages.items) |m| if (m.reactions.len > 0) return true;
            return false;
        }
    }.ready);

    ws.moderation.open(&t.ctx, bob);
    app.frame();
    try app.clickLabel("Ignore user");
    try expect(t.hasText("Confirm ignore"));
    try expectEqual(0, app.hub.count(put));
    try app.click("Cancel");
    try app.clickLabel("Ignore user");
    try app.click("Confirm ignore");
    try app.waitLabel("Unignore user");
    try expectEqualStrings("{\"ignored_users\":{\"@eve:matrix.test\":{\"org.example\":1},\"" ++ bob ++ "\":{}},\"org.example\":true}", try moderation_test.lastBody(&app.hub, put));
    app.escape();
    try wait(&app, isHidden);
    try expect(!t.hasText("from bob") and !t.hasText("Accept"));
    try expect(t.hasText("from carol") and t.hasText("an answer"));
    for (ws.reader.messages.items) |m| {
        try expectEqual(0, m.reactions.len);
        if (m.reply_to) |reply| try expect(reply.body == null and reply.sender == null);
    }
    ws.main_view = .notifications;
    app.frame();
    try expect(!t.hasText("Accept"));
    ws.main_view = .timeline;

    // What comes now is hidden too.
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"again\"}");
    try app.hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"later\"}");
    try app.waitText("later");
    try expect(!t.hasText("again"));

    ws.settings.is_open = true;
    ws.settings.tab = .privacy;
    app.frame();
    try expect(t.hasText("Ignored users") and t.hasText("Robert") and t.hasText("eve"));
    // Sorted by ID, so the first one.
    try app.click("Unignore");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return ignoredCount(x) == 1;
        }
    }.ready);
    try expectEqualStrings("{\"ignored_users\":{\"@eve:matrix.test\":{\"org.example\":1}},\"org.example\":true}", try moderation_test.lastBody(&app.hub, put));
    try app.click("Unignore");
    try app.waitText("You ignore nobody.");
    ws.settings.is_open = false;
    try app.waitText("from bob");
    try app.waitText("again");
    try app.waitText("Accept");
}

test "nobody ignores themselves, and a refused request says so" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    ws.moderation.open(&t.ctx, alice);
    app.frame();
    try expect(t.hasText("Copy ID") and !app.hasLabel("Ignore user"));
    _ = ws.worker.submit(.{ .set_ignored_user = .{ .user_id = alice, .ignored = true } }).?;
    try app.waitText("Action failed: the server did not understand it");
    try expectEqual(0, app.hub.count(put));

    app.hub.fault = .{ .match = put, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    ws.moderation.open(&t.ctx, bob);
    app.frame();
    try app.clickLabel("Ignore user");
    try app.click("Confirm ignore");
    try app.waitText("Could not ignore them: not allowed");
    try app.click("Retry");
    try app.waitLabel("Unignore user");
    try app.clickLabel("Unignore user");
    try app.waitLabel("Ignore user");
    try expectEqualStrings("{\"ignored_users\":{}}", try moderation_test.lastBody(&app.hub, put));
}

test "an ignored user is no search result, and is in no room kept from before" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    // Leaves the room, which keeps its page.
    ws.pending_select = try std.heap.c_allocator.dupe(u8, "!other:matrix.test");
    app.frame();
    app.frame();
    try expectEqual(1, ws.pages.items.len);
    ws.search.searched = true;
    for ([_]Text{ bob, carol }) |sender| try ws.search.hits.append(ws.search.arena.allocator(), .{ .room_id = room, .event_id = sender, .sender = sender, .timestamp_ms = 1, .snippet = "found" });
    ws.main_view = .search;
    app.frame();
    try expect(app.tester.hasText("2 results") and app.tester.hasText("Robert"));

    try setIgnored(&app, "{\"ignored_users\":{\"" ++ bob ++ "\":{}}}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return ignoredCount(x) == 1;
        }
    }.ready);
    try expectEqual(0, ws.pages.items.len);
    app.frame();
    try expect(app.tester.hasText("1 result") and !app.tester.hasText("Robert"));
}

test "the push rules do not count what an ignored user wrote" {
    const matrix = @import("matrix");
    const TestHomeserver = @import("client/TestHomeserver.zig");
    const gpa = std.heap.c_allocator;
    var hub: TestHomeserver = undefined;
    try hub.start(&.{.{ .id = room, .encrypted = false, .members = &.{ alice, bob, carol } }});
    defer hub.deinit();
    try hub.register(alice, "A");
    hub.push_rules = "{\"global\":{\"underride\":[{\"rule_id\":\".m.rule.message\",\"default\":true,\"enabled\":true,\"conditions\":[{\"kind\":\"event_match\",\"key\":\"type\",\"pattern\":\"m.room.message\"}],\"actions\":[\"notify\"]}]}}";
    const a = hub.arena.allocator();
    try hub.account_data.put(a, list_path, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"ignored_users\":{\"" ++ bob ++ "\":{}}}", .{}));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: @import("SecretStore.zig").Fake = .{};
    defer keyring.deinit();
    var url: [64]u8 = undefined;
    var session = try matrix.auth.Session.init(gpa, .{
        .base_url = try hub.server.baseUrl(&url),
        .scheme_policy = @import("session.zig").scheme_policy,
        .user_id = alice,
        .device_id = "A",
        .access_token = "tok-A",
    });
    defer session.deinit(gpa);
    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.syncs > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    try hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"from carol\"}");
    try hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"from bob\"}");
    try hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"the end\"}");
    var count: u32 = 0;
    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        for (worker.notices.items) |notice| {
            count += notice.count;
            try expect(std.mem.find(u8, notice.body, "bob") == null and std.mem.find(u8, notice.sender, "bob") == null);
        }
        const is_last = for (worker.notices.items) |notice| {
            if (std.mem.eql(u8, notice.body, "the end")) break true;
        } else false;
        Inbox.Notices.free(&worker.notices);
        if (is_last) break;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    } else return error.NoNotice;
    try expectEqual(2, count);
}
