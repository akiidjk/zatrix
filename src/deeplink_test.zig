//! Links to rooms, messages and people, from outside and in messages, against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const DeepLink = @import("client/DeepLink.zig");
const MessageText = @import("ui/MessageText.zig");

const desktop = @import("main.zig");
const moderation = @import("moderation_test.zig");
const App = moderation.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const dave = "@dave:elsewhere.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";
const join_path = "/join/";
const create_path = "POST /_matrix/client/v3/createRoom";

const Expected = struct { link: Text, room: ?Text = null, user: ?Text = null, event: ?Text = null, via: []const Text = &.{} };

test "links to rooms, messages and people are read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Expected{
        .{ .link = "matrix:r/lobby:a.example", .room = "#lobby:a.example" },
        .{ .link = "MATRIX:r/lobby:a.example", .room = "#lobby:a.example" },
        .{ .link = "matrix:r/lobby:a.example:8448", .room = "#lobby:a.example:8448" },
        .{ .link = "matrix:r/a%2Fb%20:a.example" },
        .{ .link = "matrix:r/a%2Fb:a.example", .room = "#a/b:a.example" },
        .{ .link = "matrix:r/caf%C3%A9:a.example", .room = "#café:a.example" },
        .{ .link = "matrix:roomid/abc:a.example?via=b.example&via=c.example:8448", .room = "!abc:a.example", .via = &.{ "b.example", "c.example:8448" } },
        .{ .link = "matrix:roomid/abc:a.example/e/x%2Fy_Z-1?action=join&via=b.example", .room = "!abc:a.example", .event = "$x/y_Z-1", .via = &.{"b.example"} },
        .{ .link = "matrix:r/lobby:a.example/e/event", .room = "#lobby:a.example", .event = "$event" },
        // Rooms of version 12 have no server in the ID.
        .{ .link = "matrix:roomid/-31hneApxJ_1o-63DmFrpeqnkFfWppnzWso1JvH3ogLM", .room = "!-31hneApxJ_1o-63DmFrpeqnkFfWppnzWso1JvH3ogLM" },
        .{ .link = "matrix:u/dave:a.example?action=chat", .user = "@dave:a.example" },
        .{ .link = "matrix:u/dave:a.example?org.example.new=1&action=later", .user = "@dave:a.example" },
        .{ .link = "matrix:r/lobby:a.example#later", .room = "#lobby:a.example" },
        .{ .link = "https://matrix.to/#/#lobby:a.example", .room = "#lobby:a.example" },
        .{ .link = "https://matrix.to/#/%23lobby%3Aa.example", .room = "#lobby:a.example" },
        .{ .link = "HTTPS://Matrix.To/#/%23lobby%3Aa.example", .room = "#lobby:a.example" },
        .{ .link = "https://matrix.to/#/!abc:a.example?via=b.example&via=%5B::1%5D:80", .room = "!abc:a.example", .via = &.{ "b.example", "[::1]:80" } },
        .{ .link = "https://matrix.to/#/!abc:a.example/$x/y+z?via=b.example", .room = "!abc:a.example", .event = "$x/y+z", .via = &.{"b.example"} },
        .{ .link = "https://matrix.to/#/#lobby:a.example/%24event:a.example", .room = "#lobby:a.example", .event = "$event:a.example" },
        .{ .link = "https://matrix.to/#/@dave:a.example", .user = "@dave:a.example" },
    }) |case| {
        const link = DeepLink.parse(a, case.link) catch |err| {
            if (case.room == null and case.user == null) continue;
            std.debug.print("{s}\n", .{case.link});
            return err;
        };
        switch (link.target) {
            .room => |id| try expectEqualStrings(case.room.?, id),
            .user => |id| try expectEqualStrings(case.user.?, id),
        }
        try expectEqual(case.event == null, link.event == null);
        if (case.event) |event| try expectEqualStrings(event, link.event.?);
        try expectEqual(case.via.len, link.via.len);
        for (case.via, link.via) |server, found| try expectEqualStrings(server, found);
    }
    try expectEqual(.join, (try DeepLink.parse(a, "matrix:r/a:b.example?action=join")).action.?);
    try expectEqual(.chat, (try DeepLink.parse(a, "matrix:u/a:b.example?action=chat")).action.?);
    try expectEqual(null, (try DeepLink.parse(a, "matrix:u/a:b.example?action=delete")).action);
    // Hundreds of servers are of no use.
    const many = "matrix:roomid/a:b.example?via=a.example" ++ "&via=b.example" ++ "&via=c.example&via=d.example&via=e.example&via=f.example&via=g.example&via=h.example&via=i.example&via=j.example";
    try expectEqual(8, (try DeepLink.parse(a, many)).via.len);
}

test "hostile and broken links are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{
        "",                                         "matrix:",                                       "matrix:r",
        "matrix:r/",                                "matrix:r/lobby",                                "matrix:r/:a.example",
        "matrix:x/lobby:a.example",                 "matrix:R/lobby:a.example",                      "matrix://r/lobby:a.example",
        "matrix:/r/lobby:a.example",                "matrix:r//lobby:a.example",                     "matrix:r/lobby:a.example/",
        "matrix:r/lobby:a.example/x/event",         "matrix:r/lobby:a.example/e",                    "matrix:r/lobby:a.example/e/",
        "matrix:r/lobby:a.example/e/event/more",    "matrix:u/dave:a.example/e/event",               "matrix:u/Not Valid:a.example",
        "matrix:u/dave",                            "matrix:r/lobby:a_b!",                           "matrix:r/lobby:a.example:99999999",
        // Percent encoding that is cut off, wrong, no UTF-8, or hides something.
        "matrix:r/lobby%",                          "matrix:r/lobby%4:a.example%4",                  "matrix:r/lobby%zz:a.example",
        "matrix:r/lobby%+1:a.example",              "matrix:r/lobby%ff:a.example",                   "matrix:r/lobby%00:a.example",
        "matrix:r/lobby%0a:a.example",              "matrix:r/lobby%7f:a.example",                   "matrix:r/lobby%5c:a.example",
        "matrix:r/lobby%E2%80%AE:a.example",        "matrix:r/lobby\n:a.example",                    "matrix:r/lobby:a.example?x=%",
        // Paths.
        "matrix:roomid/..",                         "matrix:roomid/%2e%2e",                          "matrix:roomid/..%2F..%2Fadmin",
        "matrix:roomid/a/../b",                     "https://matrix.to/#/!..",                       "https://matrix.to/#/!a:b.example/../$x",
        "https://matrix.to/#/!a:b.example/$x/../y",
        // Servers.
        "matrix:r/a:b.example?via=",                     "matrix:r/a:b.example?via=bad%20name",
        "matrix:r/a:b.example?via=x.example/path",  "matrix:r/a:b.example?via=user@x.example",
        // Other schemes and hosts.
              "https://matrix.to/",
        "https://matrix.to/#/",                     "https://matrix.to/#/lobby:a.example",           "https://matrix.to/#/+group:a.example",
        "https://matrix.to/!a:b.example",           "http://matrix.to/#/!a:b.example",               "https://matrix.to.evil.example/#/!a:b.example",
        "https://evil.example/#/!a:b.example",      "https://matrix.to@evil.example/#/!a:b.example", "javascript:alert(1)",
        "file:///etc/passwd",                       "element://vector/room",                         " matrix:r/a:b.example",
    }) |link| try std.testing.expectError(error.InvalidLink, DeepLink.parse(a, link));

    const long: Text = "matrix:r/" ++ @as([DeepLink.max_len]u8, @splat('a')) ++ ":b.example";
    try std.testing.expectError(error.InvalidLink, DeepLink.parse(a, long));
    // It stays too long while it waits, and never writes past its place.
    var pending: DeepLink.Pending = .{};
    pending.hold(long);
    try std.testing.expectError(error.InvalidLink, DeepLink.parse(a, pending.get().?));
    pending.hold("matrix:r/a:b.example");
    try expectEqualStrings("matrix:r/a:b.example", pending.get().?);
    pending.clear();
    try expectEqual(null, pending.get());
}

test "random links never crash, and what they give is valid" {
    var random: std.Random.DefaultPrng = .init(11);
    const rng = random.random();
    const pieces = [_]Text{ "matrix:", "https://matrix.to/#/", "r/", "roomid/", "u/", "/e/", "?via=", "&", "action=join", "#", "!", "@", "$", "%", "%2F", "%C3", "%A9", "%23", "..", ":", "a.example", "x", "\xff", "\x00", "/" };
    var buffer: [4096]u8 = undefined;
    for (0..50_000) |_| {
        var link: [200]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&link);
        writer.writeAll(pieces[rng.uintLessThan(usize, 2)]) catch unreachable;
        for (0..rng.uintLessThan(usize, 10)) |_| writer.writeAll(pieces[rng.uintLessThan(usize, pieces.len)]) catch break;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const found = DeepLink.parse(fixed.allocator(), writer.buffered()) catch |err| {
            // The memory that a link needs has a small limit.
            try expectEqual(error.InvalidLink, err);
            continue;
        };
        const id = switch (found.target) {
            .room, .user => |id| id,
        };
        try expect(id.len <= 255 and std.unicode.utf8ValidateSlice(id));
        for (id) |byte| try expect(byte > ' ' and byte != 0x7f);
    }
}

fn follow(app: *App, link: Text) void {
    _ = app.state.workspace.link.holdLast(&.{ "https://a.example/", link });
    app.frame();
    app.frame();
}

fn wait(app: *App, comptime ready: fn (*App) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (ready(app)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn isAt(app: *App, id: Text) bool {
    const workspace = &app.state.workspace;
    return workspace.main_view == .timeline and std.mem.eql(u8, workspace.selected orelse "", id) and !workspace.create.is_open;
}

var in_browser: usize = 0;

fn remember(_: Text) bool {
    in_browser += 1;
    return true;
}

test "a link to a joined room opens it, at the message" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    try app.hub.receiveMessage(other, alice, "{\"msgtype\":\"m.text\",\"body\":\"over there\"}");
    try app.hub.setState(other, "m.room.canonical_alias", "", alice, "{\"alias\":\"#attic:matrix.test\",\"alt_aliases\":[\"#loft:matrix.test\",7,\"no alias\"]}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |found| if (found.aliases.len == 2) return true;
            return false;
        }
    }.ready);

    follow(&app, "matrix:roomid/other:matrix.test");
    try expect(isAt(&app, other));
    follow(&app, "https://matrix.to/#/!room:matrix.test");
    try expect(isAt(&app, room));
    for ([_]Text{ "matrix:r/attic:matrix.test", "https://matrix.to/#/%23loft:matrix.test" }) |link| {
        follow(&app, "matrix:roomid/room:matrix.test");
        workspace.main_view = .home;
        follow(&app, link);
        try expect(isAt(&app, other));
    }

    follow(&app, "matrix:roomid/room:matrix.test/e/event0");
    try expect(isAt(&app, room));
    try expect(workspace.search.isTarget("$event0"));
    try app.waitText("from bob");
    // A message that is not there says so.
    follow(&app, "https://matrix.to/#/!room:matrix.test/$missing");
    try app.waitText("This message is too old to jump to.");
    try expect(isAt(&app, room));

    // Every way leaves the servers alone.
    try expectEqual(0, app.hub.count(join_path));
}

test "a link to another room only asks to join it" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    for ([_][2]Text{
        .{ "matrix:r/news:elsewhere.test?action=join&via=one.test", "#news:elsewhere.test" },
        .{ "https://matrix.to/#/!far:elsewhere.test/$event?via=one.test", "!far:elsewhere.test" },
    }) |case| {
        follow(&app, case[0]);
        try expect(workspace.create.is_open and workspace.create.kind == .join);
        try expectEqualStrings(case[1], workspace.create.address.text());
        try expect(app.tester.hasText("Joins through one.test"));
        try expectEqualStrings(room, workspace.selected.?);
        app.tester.settle(0.5);
        try expectEqual(0, app.hub.count(join_path));
        try app.click("Cancel");
        try expect(!workspace.create.is_open and workspace.link.get() == null);
    }

    // The servers of the link go with it once the user agrees, and not with another address.
    follow(&app, "matrix:roomid/far:elsewhere.test?via=one.test&via=two.test");
    try app.click("Join room");
    try app.waitText("Could not join the room: not found.");
    try expectEqual(1, app.hub.count("/join/%21far%3Aelsewhere.test?via=one.test&via=two.test"));
    workspace.create.address.set("#mine:matrix.test");
    app.frame();
    try expect(!app.tester.hasText("Joins through"));
    try app.click("Cancel");

    // A pasted link is an address too.
    workspace.create.open(&app.tester.ctx, .join, null);
    workspace.create.address.set(" https://matrix.to/#/%23pasted:elsewhere.test?via=three.test ");
    app.frame();
    try app.click("Join room");
    try app.waitText("Could not join the room: not found.");
    try expectEqual(1, app.hub.count("/join/%23pasted%3Aelsewhere.test?via=three.test"));
    const before = app.hub.count(join_path);
    workspace.create.address.set("matrix:u/dave:elsewhere.test");
    app.frame();
    try app.click("Join room");
    try app.waitText("This is not a link to a room.");
    try expectEqual(before, app.hub.count(join_path));

    // What is being typed stays until the dialog is closed.
    follow(&app, "matrix:r/later:elsewhere.test");
    try expectEqualStrings("matrix:u/dave:elsewhere.test", workspace.create.address.text());
    try app.click("Cancel");
    app.frame();
    try expectEqualStrings("#later:elsewhere.test", workspace.create.address.text());
}

test "a link to a person opens their chat, or only offers one" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    {
        // An invite of the same person is not accepted by a link either.
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.invites.append(app.hub.arena.allocator(), .{ .room = "!hello:matrix.test", .sender = dave, .user = alice });
    }
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.worker.rooms.invites.len > 0;
        }
    }.ready);
    follow(&app, "matrix:u/dave:elsewhere.test?action=chat");
    try expect(workspace.new_message.is_open);
    try expectEqualStrings(dave, workspace.new_message.search.query.text());
    app.tester.settle(0.5);
    try expectEqual(0, app.hub.count(create_path));
    try expectEqual(0, app.hub.count(join_path));
    app.escape();

    const a = app.hub.arena.allocator();
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.account_data.put(a, "user/%40alice%3Amatrix.test/account_data/m.direct", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"" ++ bob ++ "\":[\"" ++ room ++ "\"]}", .{}));
    }
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"more\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |found| if (found.direct_user != null) return true;
            return false;
        }
    }.ready);
    workspace.main_view = .home;
    follow(&app, "https://matrix.to/#/@bob:matrix.test");
    app.frame();
    try expect(isAt(&app, room) and !workspace.new_message.is_open);

    // There is no chat with oneself.
    follow(&app, "matrix:u/alice:matrix.test");
    try expect(workspace.settings.is_open and workspace.settings.tab == .account);
    try expectEqual(0, app.hub.count(create_path));
}

test "a clicked link to Matrix stays in the app, and others go to the browser" {
    const before = MessageText.open_url;
    MessageText.open_url = remember;
    defer MessageText.open_url = before;
    in_browser = 0;
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"[the other one](matrix:roomid/other:matrix.test)\"}");
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"matrix:r/news:elsewhere.test\"}");
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"https://a.example/page\"}");
    // The room list shows the latest one too.
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"that is all\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.reader.messages.items.len == 5 and x.tester.hasText("the other one");
        }
    }.ready);
    try app.clickLabel("matrix:r/news:elsewhere.test");
    app.frame();
    try expectEqualStrings("#news:elsewhere.test", workspace.create.address.text());
    try app.click("Cancel");
    try app.clickLabel("https://a.example/page");
    try expectEqual(1, in_browser);
    try app.clickLabel("the other one, matrix:roomid/other:matrix.test");
    app.frame();
    try expect(isAt(&app, other));
    try expectEqual(1, in_browser);
    try expectEqual(0, app.hub.count(join_path));
}

test "a link that is not valid says so, and can be dismissed" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    for ([_]Text{ "matrix:r/lobby%zz", "matrix:" ++ @as([5000]u8, @splat('a')) }) |link| {
        follow(&app, link);
        try expect(app.tester.hasText("This Matrix link is not valid.") and isAt(&app, room));
        try app.click("Dismiss");
        try expect(!app.tester.hasText("This Matrix link is not valid."));
    }
    // Not for this app.
    follow(&app, "https://b.example/");
    try expectEqual(null, app.state.workspace.link.get());
}

test "a link waits for the sign-in and the first sync, and one at most" {
    var hub: @import("client/TestHomeserver.zig") = undefined;
    try hub.start(&.{ .{ .id = room, .encrypted = false, .members = &.{alice} }, .{ .id = other, .encrypted = false, .members = &.{alice} } });
    defer hub.deinit();
    try hub.register(alice, "A");
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.heap.c_allocator);
    defer std.heap.c_allocator.free(root);
    var state: desktop.State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1160, .height = 1000 });
    defer tester.deinit();
    try desktop.settleRequest(&state, &tester);

    const waiting = "A Matrix link opens once your rooms are here.";
    try std.testing.expect(state.workspace.link.holdLast(&.{"matrix:r/dropped:elsewhere.test"}));
    tester.settle(0.1);
    try expect(tester.hasText(waiting));
    try tester.clickText("Cancel");
    tester.settle(0.1);
    try expect(!tester.hasText(waiting) and state.workspace.link.get() == null);

    try std.testing.expect(state.workspace.link.holdLast(&.{"matrix:r/replaced:elsewhere.test"}));
    try std.testing.expect(state.workspace.link.holdLast(&.{"matrix:roomid/other:matrix.test"}));
    var url: [64]u8 = undefined;
    state.server.set(try hub.server.baseUrl(&url));
    state.user.set("alice");
    state.password.set("synthetic");
    tester.settle(0.1);
    try tester.clickText("Sign in");
    try desktop.settleRequest(&state, &tester);
    for (0..4000) |_| {
        tester.ctx.changed = true;
        tester.settle(0.05);
        if (std.mem.eql(u8, state.workspace.selected orelse "", other)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expect(state.workspace.link.get() == null and !state.workspace.create.is_open);

    // Neither a link nor what a dialog kept of one is there for the next account.
    state.workspace.link.hold("matrix:r/private:elsewhere.test");
    state.workspace.create.link.hold("matrix:r/private:elsewhere.test");
    state.workspace.resetSession(io, &tester.ctx);
    try expect(state.workspace.link.get() == null and state.workspace.create.link.get() == null);
}

test "the notifications page shows the pictures of rooms" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    var pixels: [96 * 96 * 4]u8 = @splat(90);
    const png = try ui.png.encode(std.testing.allocator, .{ .bytes = &pixels, .width = 96, .height = 96 });
    defer std.testing.allocator.free(png);
    const url = try app.hub.addMedia(png);
    try app.hub.setState(other, "m.room.avatar", "", alice, try std.fmt.allocPrint(app.tester.ctx.alloc(), "{{\"url\":\"{s}\"}}", .{url}));
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.unread = .{ .room = other, .count = 3 };
    }
    try app.hub.receiveMessage(other, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    workspace.main_view = .notifications;
    // Beside the list, which has the picture too.
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.tester.ctx.nodes.items) |node| {
                if (node.content == .image and node.content.image.source == .pixels and node.rect.x > 340 and node.rect.w == 32) return true;
            }
            return false;
        }
    }.ready);
    // A room without a picture keeps its initial.
    try expect(!app.tester.hasText("You're all caught up"));
}
