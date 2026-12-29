//! Direct chats, in the window against the loopback homeserver.
const std = @import("std");
const Inbox = @import("Inbox.zig");
const App = @import("moderation_test.zig").App;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const dave = "@dave:elsewhere.test";
const room = "!room:matrix.test";
const create = "POST /_matrix/client/v3/createRoom";
const marks = "/account_data/m.direct";

fn waitDirect(app: *App, user: Text) !Inbox.Room {
    const workspace = &app.state.workspace;
    for (0..4000) |_| {
        app.frame();
        for (workspace.worker.rooms.items) |found| {
            if (std.mem.eql(u8, found.direct_user orelse "", user) and std.mem.eql(u8, workspace.selected orelse "", found.id)) return found;
        }
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.NoDirectChat;
}

fn select(app: *App, id: Text) !void {
    app.state.workspace.pending_select = try std.heap.c_allocator.dupe(u8, id);
    app.frame();
}

fn lastBody(app: *App, part: Text) ![]const u8 {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    var index = app.hub.log.items.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.find(u8, app.hub.log.items[index], part) != null) return app.hub.bodies.items[index];
    }
    return error.NoRequest;
}

test "a direct chat starts from the list, is marked for other clients, and opens again instead of a second one" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const a = app.hub.arena.allocator();
    // Of another client. It stays as it is.
    try app.hub.account_data.put(a, "user/%40alice%3Amatrix.test" ++ marks, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"@carol:matrix.test\":[\"!old:matrix.test\"]}", .{}));
    app.hub.directory = "{\"results\":[{\"user_id\":\"" ++ dave ++ "\",\"display_name\":\"David\"},{\"user_id\":\"no id\"}]}";

    try app.clickLabel("Direct messages");
    try app.waitText("No direct messages yet");
    try app.click("Start one");
    try app.waitText("Name or @user:server");
    // People of the shared rooms are there without a search, and the own account is not.
    try std.testing.expect(app.tester.hasText("Robert") and app.tester.hasText("@carol:matrix.test"));
    app.tester.typeText("dav");
    try app.waitText("David");
    try std.testing.expect(app.tester.hasText(dave));
    try std.testing.expectEqualStrings("{\"search_term\":\"dav\",\"limit\":20}", try lastBody(&app, "user_directory/search"));
    try app.click("David");
    const chat = try waitDirect(&app, dave);
    try std.testing.expect(!app.state.workspace.new_message.is_open);
    try std.testing.expectEqualStrings(dave, chat.title);
    const body = try lastBody(&app, create);
    for ([_]Text{ "\"is_direct\":true", "\"invite\":[\"" ++ dave ++ "\"]", "\"preset\":\"trusted_private_chat\"" }) |part| try std.testing.expect(std.mem.find(u8, body, part) != null);
    const marked = try lastBody(&app, "PUT /_matrix/client/v3/user/%40alice%3Amatrix.test" ++ marks);
    try std.testing.expect(std.mem.find(u8, marked, "\"@carol:matrix.test\":[\"!old:matrix.test\"]") != null and std.mem.find(u8, marked, chat.id) != null);
    // The next sync replaces the rooms.
    const chat_id = try a.dupe(u8, chat.id);

    try select(&app, room);
    app.state.workspace.new_message.open(&app.tester.ctx, dave);
    app.frame();
    _ = app.tester.key(.enter);
    _ = try waitDirect(&app, dave);
    try std.testing.expectEqual(1, app.hub.count(create));

    // After they left, a message there would reach nobody.
    try app.hub.setState(chat_id, "m.room.member", dave, dave, "{\"membership\":\"leave\"}");
    for (0..4000) |_| {
        app.frame();
        const left = for (app.state.workspace.worker.rooms.items) |found| {
            if (found.direct_left) break true;
        } else false;
        if (left) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.StillThere;
    try std.testing.expect(@import("ui/NewMessage.zig").existing(app.state.workspace.worker.rooms.items, dave) == null);
}

test "the card of a user leads to a direct chat, and says when it cannot be encrypted or started" {
    if (Inbox.Crypto.enabled) return error.SkipZigTest;
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    app.hub.fault = .{ .match = create, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    app.state.workspace.moderation.open(&app.tester.ctx, bob);
    app.frame();
    try app.click("Message");
    try app.waitText("End-to-end encryption is not available here, so the server can read a new chat.");
    try std.testing.expectEqual(0, app.hub.count(create));
    _ = app.tester.key(.enter);
    try app.waitText("The homeserver does not allow this chat.");
    _ = app.tester.key(.enter);
    _ = try waitDirect(&app, bob);

    // Nothing to message about on the own card.
    app.state.workspace.moderation.open(&app.tester.ctx, alice);
    app.frame();
    try std.testing.expect(app.tester.hasText("Copy ID") and !app.tester.hasText("Message"));
}

test "an accepted direct invite is a direct chat, and writing to its sender accepts it" {
    for ([_]bool{ false, true }) |by_message| {
        var app: App = undefined;
        try app.start(alice, "{}");
        defer app.deinit();
        {
            app.hub.mutex.lockUncancelable(io);
            defer app.hub.mutex.unlock(io);
            try app.hub.invites.append(app.hub.arena.allocator(), .{ .room = "!hello:matrix.test", .sender = dave, .user = alice });
        }
        // Any event ends the running sync.
        try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
        try app.waitText("Accept");
        // An unnamed direct invite shows the inviter's name, never the raw Matrix room ID.
        try std.testing.expect(!app.tester.hasText("!hello:matrix.test"));
        try std.testing.expect(app.tester.hasText("dave"));
        try std.testing.expect(app.tester.hasText("Direct message"));
        try std.testing.expect(app.tester.hasText(dave));
        if (by_message) {
            app.state.workspace.new_message.open(&app.tester.ctx, dave);
            app.frame();
            _ = app.tester.key(.enter);
        } else try app.click("Accept");
        const chat = try waitDirect(&app, dave);
        try std.testing.expectEqualStrings("!hello:matrix.test", chat.id);
        try std.testing.expectEqual(0, app.hub.count(create));
    }
}
