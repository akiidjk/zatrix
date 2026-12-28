//! The order of rooms in a Space and the ones it suggests, against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const Children = @import("client/SpaceChildren.zig");
const moderation = @import("moderation_test.zig");
const App = moderation.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";
const space = "!space:matrix.test";
const child_path = "/_matrix/client/v3/rooms/%21space%3Amatrix.test/state/m.space.child/";

test "an order between two others is valid and lies between them" {
    var buffer: [Children.max_order]u8 = undefined;
    const long: Text = &@as([Children.max_order]u8, @splat('a'));
    const top: Text = &@as([Children.max_order]u8, @splat('~'));
    for ([_][2]?Text{
        .{ null, null },    .{ "a", null },     .{ null, "a" },    .{ "a", "b" },   .{ "a", "ab" },  .{ "a", "a!" },
        .{ "a", "a !" },    .{ "~", null },     .{ "~~~", null },  .{ null, "!" },  .{ null, " !" }, .{ "az", "b" },
        .{ "a~~", "b" },    .{ "a ", "a!" },    .{ "abc", "abd" }, .{ long, null }, .{ long, "b" },  .{ "Z", "a" },
        .{ null, "    !" }, .{ "a", "a    !" },
    }) |pair| {
        const order = Children.between(pair[0], pair[1], &buffer) orelse {
            std.debug.print("nothing between {?s} and {?s}\n", .{ pair[0], pair[1] });
            return error.NoOrder;
        };
        try expect(Children.isValid(order));
        if (pair[0]) |before| try expect(std.mem.lessThan(u8, before, order));
        if (pair[1]) |after| try expect(std.mem.lessThan(u8, order, after));
    }
    // No room, the wrong way round, the same, or not valid.
    for ([_][2]?Text{
        .{ "a", "a " }, .{ null, " " }, .{ "b", "a" },   .{ "a", "a" },      .{ "ab", "a" },
        .{ top, null }, .{ "", null },  .{ null, "\n" }, .{ "a\x7f", null }, .{ "a" ++ @as([Children.max_order]u8, @splat('a')), null },
    }) |pair| try expectEqual(null, Children.between(pair[0], pair[1], &buffer));
}

test "random neighbours keep their order while there is room" {
    var random: std.Random.DefaultPrng = .init(7);
    const rng = random.random();
    for (0..20_000) |_| {
        var storage: [2][4]u8 = undefined;
        var pair: [2]Text = undefined;
        for (&storage, &pair) |*bytes, *text| {
            // The edges of the alphabet are what goes wrong.
            for (bytes) |*byte| byte.* = " !~}aO"[rng.uintLessThan(usize, 6)];
            text.* = bytes[0..rng.intRangeAtMost(usize, 1, 4)];
        }
        const before = pair[0];
        const after = pair[1];
        var buffer: [Children.max_order]u8 = undefined;
        if (Children.between(before, after, &buffer)) |order| {
            try expect(Children.isValid(order) and std.mem.lessThan(u8, before, order) and std.mem.lessThan(u8, order, after));
        } else if (std.mem.lessThan(u8, before, after)) {
            // Only spaces follow what they share.
            try expect(std.mem.startsWith(u8, after, before));
            for (after[before.len..]) |byte| try expectEqual(' ', byte);
        }
    }
}

test "a place needs one new order, or new ones from the start" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try Children.place(a, &.{ "a", "x", "b", null }, 1);
    try expect(one.len == 1 and one[0].index == 1);
    // The end of the ordered ones, and the start of a Space without any.
    try expectEqual(1, (try Children.place(a, &.{ "a", null, null }, 1)).len);
    try expectEqual(1, (try Children.place(a, &.{ null, null, null }, 0)).len);
    for ([_]struct { orders: []const ?Text, index: usize, count: usize }{
        // The rooms before it have no order, so they need one. The ones after it do not.
        .{ .orders = &.{ null, null, null, null }, .index = 1, .count = 2 },
        .{ .orders = &.{ "a", null, null, null }, .index = 2, .count = 3 },
        // No room between the neighbours.
        .{ .orders = &.{ "a", null, "a ", "b", null }, .index = 1, .count = 4 },
        .{ .orders = &.{ "a", "x", "a", null }, .index = 1, .count = 3 },
    }) |case| {
        const placed = try Children.place(a, case.orders, case.index);
        try expectEqual(case.count, placed.len);
        for (placed, 0..) |item, index| {
            try expect(item.index == index and Children.isValid(item.order));
            if (index > 0) try expect(std.mem.lessThan(u8, placed[index - 1].order, item.order));
        }
    }
    // Many rooms still have room between them.
    const many: [500]?Text = @splat(null);
    const placed = try Children.place(a, &many, 499);
    var buffer: [Children.max_order]u8 = undefined;
    for (placed[1..], placed[0 .. placed.len - 1]) |item, before| try expect(Children.between(before.order, item.order, &buffer) != null);
}

test "a missing or invalid order comes after every valid one" {
    try expectEqual(.lt, Children.compare("~", null));
    try expectEqual(.lt, Children.compare("~", ""));
    try expectEqual(.lt, Children.compare("~", "\x1f"));
    try expectEqual(.lt, Children.compare("b", &@as([51]u8, @splat('a'))));
    try expectEqual(.eq, Children.compare(null, "ä"));
    try expectEqual(.gt, Children.compare("a", "Z"));
}

fn wait(app: *App, context: anytype, comptime ready: fn (*App, @TypeOf(context)) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (ready(app, context)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

const Child = struct { id: Text, content: Text };

/// A Space of alice, whose level there is `level`. Rooms besides hers are ones that she has not joined.
fn addSpace(app: *App, level: Text, children: []const Child) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = space, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Cedar\"}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aspen\"}");
    try app.hub.setState(space, "m.room.create", "", bob, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(space, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(space, "m.room.power_levels", "", bob, level);
    for (children) |child| try app.hub.setState(space, "m.space.child", child.id, bob, child.content);
    try app.hub.setState(space, "m.room.name", "", bob, "{\"name\":\"Garden\"}");
    try wait(app, {}, struct {
        fn ready(x: *App, _: void) bool {
            const spaces = x.state.workspace.worker.rooms.spaces;
            return spaces.len > 0 and std.mem.eql(u8, spaces[0].title, "Garden");
        }
    }.ready);
}

const moderator = "{\"users\":{\"" ++ alice ++ "\":100}}";
const via = "\"via\":[\"one.test\",\"two.test\"]";

fn overview(app: *App) !void {
    app.state.workspace.showSpace(space);
    try app.waitText("Rooms in this Space");
    try app.waitGone("Loading rooms…");
}

fn labelled(app: *App, label: Text) ?ui.Rect {
    for (app.tester.ctx.a11y_items.items) |item| {
        if (std.mem.eql(u8, item.label, label)) return app.tester.ctx.rects.get(item.id);
    }
    return null;
}

/// Whether the rows, which open the rooms, come from the top in this order.
fn isListed(app: *App, names: []const Text) bool {
    var top: f32 = 0;
    for (names) |name| {
        var buffer: [64]u8 = undefined;
        const rect = labelled(app, std.fmt.bufPrint(&buffer, "Open {s}", .{name}) catch return false) orelse return false;
        if (rect.y <= top) return false;
        top = rect.y;
    }
    return true;
}

fn content(app: *App, id: Text) ?Inbox.SpaceChild {
    const spaces = app.state.workspace.worker.rooms.spaces;
    return if (spaces.len > 0) spaces[0].child(id) else null;
}

test "the rooms of a Space follow its order, and the suggested ones have a badge" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    try addSpace(&app, moderator, &.{
        .{ .id = room, .content = "{" ++ via ++ ",\"order\":\"b\",\"suggested\":true}" },
        .{ .id = other, .content = "{" ++ via ++ ",\"order\":\"not valid\\n\"}" },
    });
    const child = content(&app, room).?;
    try expect(child.suggested and std.mem.eql(u8, child.order.?, "b"));
    try expect(!content(&app, other).?.suggested and content(&app, other).?.order == null);

    // Without the Space, the names tell.
    app.state.workspace.side_panel_open = false;
    app.frame();
    try expect(t.findText("Aspen").?.y < t.findText("Cedar").?.y);
    try overview(&app);
    try expect(isListed(&app, &.{ "Cedar", "Aspen" }));
    try expect(labelled(&app, "Do not suggest Cedar") != null);
    // The list beside it has the same order.
    const spaces = app.state.workspace.worker.rooms.spaces;
    const shown = app.state.workspace.listed(t.ctx.alloc(), app.state.workspace.worker.rooms.items, spaces[0]);
    try expect(shown.len == 2 and std.mem.eql(u8, shown[0].id, room));

    // A valid order before it wins.
    try app.hub.setState(space, "m.space.child", other, bob, "{" ++ via ++ ",\"order\":\"a\"}");
    try wait(&app, {}, struct {
        fn ready(x: *App, _: void) bool {
            return isListed(x, &.{ "Aspen", "Cedar" });
        }
    }.ready);
}

test "favourites keep their order in a Space" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const a = app.tester.ctx.alloc();
    const rooms = [_]Inbox.Room{
        .{ .id = "!a:x", .title = "A", .favourite = true },
        .{ .id = "!b:x", .title = "B", .favourite = true },
        .{ .id = "!c:x", .title = "C" },
        .{ .id = "!d:x", .title = "D" },
        .{ .id = "!e:x", .title = "E" },
    };
    const garden: Inbox.Space = .{
        .id = space,
        .title = "Garden",
        .reachable = &.{ "!a:x", "!b:x", "!c:x", "!d:x", "!e:x" },
        .children = &.{ .{ .id = "!b:x", .order = "a" }, .{ .id = "!e:x", .order = "b" }, .{ .id = "!d:x", .order = "c" } },
    };
    const shown = app.state.workspace.listed(a, &rooms, garden);
    try expectEqual(rooms.len, shown.len);
    for (shown, "ABEDC") |item, name| try expectEqual(name, item.title[0]);
    for (app.state.workspace.listed(a, &rooms, null), "ABCDE") |item, name| try expectEqual(name, item.title[0]);
}

test "a moderator suggests and moves a room, and the rest of its entry stays" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const extra = "\"org.example.note\":{\"keep\":[123456789012345678901234567890,null]}";
    try addSpace(&app, moderator, &.{
        .{ .id = room, .content = "{" ++ via ++ ",\"order\":\"m\"," ++ extra ++ "}" },
        .{ .id = other, .content = "{" ++ via ++ ",\"order\":\"d\"}" },
    });
    try overview(&app);
    try expect(isListed(&app, &.{ "Aspen", "Cedar" }));
    // The ends of the list go no further.
    try expect(labelled(&app, "Move Aspen up") == null and labelled(&app, "Move Cedar down") == null);

    try app.clickLabel("Suggest Cedar");
    try expect(labelled(&app, "Do not suggest Cedar") != null);
    try wait(&app, {}, struct {
        fn ready(x: *App, _: void) bool {
            return content(x, room).?.suggested;
        }
    }.ready);
    var body = try moderation.lastBody(&app.hub, "PUT " ++ child_path);
    for ([_]Text{ via, "\"order\":\"m\"", "\"suggested\":true", extra }) |part| try expect(std.mem.find(u8, body, part) != null);

    try app.clickLabel("Move Cedar up");
    // It shows before the server has it.
    try expect(isListed(&app, &.{ "Cedar", "Aspen" }));
    try wait(&app, {}, struct {
        fn ready(x: *App, _: void) bool {
            return std.mem.lessThan(u8, content(x, room).?.order.?, "d");
        }
    }.ready);
    try expect(isListed(&app, &.{ "Cedar", "Aspen" }));
    body = try moderation.lastBody(&app.hub, "PUT " ++ child_path);
    for ([_]Text{ via, "\"suggested\":true", extra }) |part| try expect(std.mem.find(u8, body, part) != null);
    // One room changed place, so one event is enough.
    try expectEqual(2, app.hub.count("PUT " ++ child_path));

    try app.clickLabel("Do not suggest Cedar");
    try wait(&app, {}, struct {
        fn ready(x: *App, _: void) bool {
            return !content(x, room).?.suggested;
        }
    }.ready);
    try expect(labelled(&app, "Do not suggest Cedar") == null);

    // Places among hidden rooms would surprise.
    app.state.workspace.spaces.filter.set("Cedar");
    app.frame();
    try expect(labelled(&app, "Suggest Cedar") != null and labelled(&app, "Move Cedar down") == null);

    // The controls have a line of their own in a narrow window.
    app.state.workspace.spaces.filter.set("");
    app.tester.resize(420, 1400);
    app.frame();
    const move = labelled(&app, "Move Cedar down").?;
    try expect(move.x >= 0 and move.x + move.w <= 420);
    try app.clickLabel("Move Cedar down");
    try expect(isListed(&app, &.{ "Aspen", "Cedar" }));
}

test "a refused change goes back and says so" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    try addSpace(&app, moderator, &.{
        .{ .id = room, .content = "{" ++ via ++ "}" },
        .{ .id = other, .content = "{" ++ via ++ "}" },
    });
    try overview(&app);
    app.hub.mutex.lockUncancelable(io);
    app.hub.fault = .{ .match = "PUT " ++ child_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    app.hub.mutex.unlock(io);
    try app.clickLabel("Move Aspen down");
    try app.waitText("Action failed: not allowed");
    app.frame();
    try expect(isListed(&app, &.{ "Aspen", "Cedar" }));
    try expectEqual(1, app.hub.count("PUT " ++ child_path));
}

test "only who may change the Space has the controls" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    try addSpace(&app, "{\"users\":{\"" ++ bob ++ "\":100}}", &.{.{ .id = room, .content = "{" ++ via ++ ",\"suggested\":true}" }});
    try overview(&app);
    // They see the star too.
    try expect(labelled(&app, "Suggested") != null);
    for (app.tester.ctx.a11y_items.items) |item| {
        for ([_]Text{ "Suggest ", "Do not suggest ", "Move " }) |start| try expect(!std.mem.startsWith(u8, item.label, start));
    }
}

test "a change does not bring back a room that was taken out, and sends nothing without need" {
    var party: moderation.Party = undefined;
    try party.start();
    defer party.deinit();
    try party.hub.setState(room, "m.space.child", "!gone:x.test", alice, "{}");
    try party.hub.setState(room, "m.space.child", "!same:x.test", alice, "{" ++ via ++ ",\"order\":\"a\",\"suggested\":true}");
    try party.synced("");
    try party.expect(.{ .update_space_children = .{ .space_id = room, .changes = &.{.{ .room_id = "!gone:x.test", .suggested = true }} } }, .not_found);
    try party.expect(.{ .update_space_children = .{ .space_id = room, .changes = &.{.{ .room_id = "!never:x.test", .suggested = true }} } }, .not_found);
    try party.expect(.{ .update_space_children = .{ .space_id = room, .changes = &.{.{ .room_id = "!same:x.test", .order = "\n" }} } }, .invalid_request);
    try party.expect(.{ .update_space_children = .{ .space_id = room, .changes = &.{.{ .room_id = "!same:x.test", .order = "a", .suggested = true }} } }, null);
    try expectEqual(0, party.hub.count("PUT /_matrix/client/v3/rooms/%21room%3Amatrix.test/state/m.space.child"));
}
