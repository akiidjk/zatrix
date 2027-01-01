//! The room list, the menus of rooms and Spaces, and what is in a Space, against the loopback
//! homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("moderation_test.zig").App;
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
const user_path = "/_matrix/client/v3/user/%40alice%3Amatrix.test/";
const rooms_path = "/_matrix/client/v3/rooms/";
const tag_path = user_path ++ "rooms/%21other%3Amatrix.test/tags/m.favourite";
const child_path = rooms_path ++ "%21space%3Amatrix.test/state/m.space.child/";

fn addSpace(app: *App) !void {
    try addSpaceWith(app, space, "{\"name\":\"Garden\"}", &.{});
    try wait(app, hasSpace);
}

fn addSpaceAs(app: *App, id: Text, name: Text) !void {
    try addSpaceWith(app, id, name, &.{});
}

/// Appends the Space to `hub.rooms` before any of its state events so an interleaved `/sync` cannot
/// advance the state cursor past `m.space.child` before the Space exists.
fn addSpaceWith(app: *App, id: Text, name: Text, children: []const Text) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = id, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(id, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(id, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(id, "m.room.power_levels", "", alice, "{\"users\":{\"" ++ alice ++ "\":100}}");
    for (children) |child| try app.hub.setState(id, "m.space.child", child, alice, "{\"via\":[\"matrix.test\"]}");
    try app.hub.setState(id, "m.room.name", "", alice, name);
}

fn waitLabel(app: *App, label: Text) !void {
    for (0..4000) |_| {
        app.frame();
        if (labelled(app, label) != null) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn wait(app: *App, comptime ready: fn (*App) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (ready(app)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

/// A sync may come in the middle of `addSpace`. The name is the last of its state.
fn hasSpace(app: *App) bool {
    const spaces = app.state.workspace.worker.rooms.spaces;
    return spaces.len > 0 and std.mem.eql(u8, spaces[0].title, "Garden");
}

fn isLinked(app: *App) bool {
    const spaces = app.state.workspace.worker.rooms.spaces;
    return spaces.len > 0 and spaces[0].lists(other);
}

fn isUnlinked(app: *App) bool {
    return !isLinked(app);
}

fn isFavourite(app: *App) bool {
    for (app.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.id, other)) return r.favourite;
    return false;
}

fn isNoFavourite(app: *App) bool {
    return !isFavourite(app);
}

/// A right-click on the row of the room list, which is left of everything else with that text.
fn menu(app: *App, text: Text) !void {
    const box = app.tester.findText(text) orelse return error.NoRow;
    app.tester.secondaryClick(box.x + 4, box.y + 4);
    app.frame();
}

fn labelled(app: *App, label: Text) ?ui.Rect {
    for (app.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return app.tester.ctx.rects.get(item.id);
    return null;
}

test "private chats, rooms and favourites have a section each" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const a = app.hub.arena.allocator();
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Zebra\"}");
    try app.waitText("Aardvark");
    const t = &app.tester;
    // One of them is called like a section.
    app.state.workspace.settings.list_filters = false;
    try expect(t.findText("Aardvark").?.y > t.findText("Rooms").?.y);
    // The section of the rooms is below that of the chats, whatever the names.
    try app.hub.account_data.put(a, "user/%40alice%3Amatrix.test/account_data/m.direct", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"" ++ bob ++ "\":[\"" ++ room ++ "\"]}", .{}));
    try app.hub.receiveMessage(other, alice, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |r| if (r.direct_user != null) return true;
            return false;
        }
    }.ready);
    const chats = t.findText("Direct messages").?.y;
    const rooms = t.findText("Rooms").?.y;
    try expect(chats < t.findText("Zebra").?.y and t.findText("Zebra").?.y < rooms and rooms < t.findText("Aardvark").?.y);

    try menu(&app, "Aardvark");
    try app.click("Favourited");
    // At once, and then from the server.
    try expect(t.hasText("Favourites") and t.findText("Aardvark").?.y < t.findText("Direct messages").?.y);
    try wait(&app, isFavourite);
    try expectEqual(1, app.hub.count("PUT " ++ tag_path));
    // So does Home, where it opens with a click.
    app.state.workspace.main_view = .home;
    app.frame();
    try expect(!t.hasText("Open the menu of a room and turn on Favourited to keep it here."));
    // The list on the left has the same name.
    const card = for (t.ctx.a11y_items.items) |item| {
        const rect = t.ctx.rects.get(item.id) orelse continue;
        if (std.mem.eql(u8, item.label, "Aardvark") and rect.x > 300) break rect;
    } else return error.NoCard;
    t.click(card.x + 20, card.y + card.h / 2);
    app.frame();
    try expectEqual(.timeline, app.state.workspace.main_view);
    try expectEqualStrings(other, app.state.workspace.selected.?);
    // Alt+Down goes through the list as it is drawn.
    app.state.workspace.pending_select = try std.heap.c_allocator.dupe(u8, other);
    app.frame();
    _ = t.shortcut(.{ .key = ui.Shortcut.down, .alt = true });
    app.frame();
    try expectEqualStrings(room, app.state.workspace.selected.?);

    try menu(&app, "Aardvark");
    try app.click("Favourited");
    try expect(t.findText("Aardvark").?.y > t.findText("Rooms").?.y);
    try wait(&app, isNoFavourite);
    try expectEqual(1, app.hub.count("DELETE " ++ tag_path));

    // The server refuses, so it goes back.
    app.hub.fault = .{ .match = tag_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    try menu(&app, "Aardvark");
    try app.click("Favourited");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.echoes.tags.items.len == 0;
        }
    }.ready);
    try expect(t.findText("Aardvark").?.y > t.findText("Rooms").?.y);
}

test "the menu of a room lists it in a Space, takes it out, and asks before leaving" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try addSpace(&app);
    try app.waitText("Aardvark");
    try menu(&app, "Aardvark");
    // What there is to do with a room is here, and no row has a button for it. This server sends no
    // push rules, so the notifications have a test of their own.
    for ([_]Text{ "Open", "Favourited", "Invite people", "Spaces", "Room settings", "Copy link", "Copy ID", "Leave room" }) |entry| {
        if (!t.hasText(entry)) std.debug.print("missing: {s}\n", .{entry});
        try expect(t.hasText(entry));
    }
    try expect(labelled(&app, "Room actions") == null);
    try app.click("Spaces");
    try app.click("Add to Garden");
    try expect(!t.hasText("Copy ID"));
    try wait(&app, isLinked);
    try expectEqual(1, app.hub.count("PUT " ++ child_path ++ "%21other%3Amatrix.test"));

    try menu(&app, "Aardvark");
    try app.click("Spaces");
    try app.click("Remove from Garden");
    try wait(&app, isUnlinked);

    // Escape goes back a page, then closes it.
    try menu(&app, "Aardvark");
    try app.click("Leave room");
    try expectEqual(0, app.hub.count("/leave"));
    app.escape();
    try expect(t.hasText("Copy ID"));
    app.escape();
    try expect(!t.hasText("Copy ID"));
}

test "a Space on the rail opens the room that was last open in it" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    const yard = "!yard:matrix.test";
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Zebra\"}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try addSpaceWith(&app, space, "{\"name\":\"Garden\"}", &.{ room, other });
    try wait(&app, hasSpace);
    try app.waitText("Aardvark");
    try app.waitText("Zebra");

    // At first the open room, which is in it.
    const is_zebra_first = t.findText("Zebra").?.y < t.findText("Aardvark").?.y;
    const first: Text = if (is_zebra_first) room else other;
    const second: Text = if (is_zebra_first) other else room;
    try app.click(if (is_zebra_first) "Aardvark" else "Zebra");
    try expectEqualStrings(second, ws.selected.?);
    try app.clickLabel("Garden");
    try expectEqual(.timeline, ws.main_view);
    try expect(!t.hasText("Rooms in this Space"));
    try expectEqualStrings(space, ws.space_id.?);
    try expectEqualStrings(second, ws.selected.?);
    // Once more it opens its page, and then goes back.
    try app.clickLabel("Garden");
    try expectEqual(.space_overview, ws.main_view);
    try app.clickLabel("Garden");
    try expectEqual(.timeline, ws.main_view);

    // Each Space has its own. Without one, its page is there to choose from.
    try addSpaceWith(&app, yard, "{\"name\":\"Yard\"}", &.{first});
    try waitLabel(&app, "Yard");
    try app.clickLabel("Yard");
    try expectEqualStrings(yard, ws.space_id.?);
    try expectEqual(.space_overview, ws.main_view);
    try expectEqualStrings(second, ws.selected.?);
    ws.pending_select = try std.heap.c_allocator.dupe(u8, first);
    ws.main_view = .timeline;
    app.frame();
    app.frame();
    try expectEqualStrings(first, ws.selected.?);
    try app.clickLabel("Garden");
    try expectEqualStrings(second, ws.selected.?);
    // A room from elsewhere is not one of the Space.
    try app.clickLabel("Yard");
    ws.pending_select = try std.heap.c_allocator.dupe(u8, second);
    app.frame();
    try app.clickLabel("Garden");
    try app.clickLabel("Yard");
    try expectEqualStrings(first, ws.selected.?);

    // One that was left is not opened again.
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.left = second;
    }
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.worker.rooms.items.len == 1;
        }
    }.ready);
    try app.clickLabel("Garden");
    try expectEqual(.timeline, ws.main_view);
    try expectEqualStrings(first, ws.selected.?);

    // Without any room, there is where to find or make one.
    try addSpaceAs(&app, "!field:matrix.test", "{\"name\":\"Field\"}");
    try waitLabel(&app, "Field");
    try app.clickLabel("Field");
    try expectEqual(.space_overview, ws.main_view);
    try app.clickLabel("Create or join a room");
    try app.click("New room in this Space");
    try expect(t.hasText("New room in Field"));
}

test "Details in the menu of a Space opens its page, whose card has two buttons" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try addSpaceWith(&app, space, "{\"name\":\"Garden\"}", &.{room});
    try wait(&app, hasSpace);
    // It has a tab of that name.
    ws.side_panel_open = false;
    app.frame();
    const button = labelled(&app, "Garden").?;
    t.secondaryClick(button.x + 5, button.y + 5);
    app.frame();
    try expect(t.findText("Details").?.y < t.findText("Favourited").?.y);
    try app.click("Details");
    try expect(ws.main_view == .space_overview and t.hasText("Rooms in this Space"));
    try expectEqualStrings(space, ws.space_id.?);
    for ([_]f32{ 1160, 700, 375 }) |width| {
        t.resize(width, 900);
        app.frame();
        // Beside what the card says of the Space, not over the page.
        const members = t.findText("Joined").?;
        for ([_]Text{ "Invite people", "Space settings" }) |label| {
            const rect = labelled(&app, label) orelse return error.MissingButton;
            try expect(rect.x + rect.w <= width and rect.y > 48);
            if (width > 780) try expect(rect.x > members.x and rect.y < members.y + members.h);
        }
        for ([_]Text{ "Settings", "Add room", "Create room" }) |text| try expect(!t.hasText(text));
        try expect(labelled(&app, "Space actions") == null);
    }
    // No list is beside it now, so its head has what the list offers.
    try app.clickLabel("Create or join");
    for ([_]Text{ "New room in this Space", "Add an existing room" }) |entry| try expect(t.hasText(entry));
}

test "a Space has a menu too, and can be a favourite" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    try addSpace(&app);
    const button = labelled(&app, "Garden").?;
    app.tester.secondaryClick(button.x + 5, button.y + 5);
    app.frame();
    try expect(app.tester.hasText("Create a room here") and app.tester.hasText("Add an existing room"));
    try app.click("Favourited");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.worker.rooms.spaces[0].favourite;
        }
    }.ready);
    app.tester.secondaryClick(button.x + 5, button.y + 5);
    app.frame();
    try app.click("Create a room here");
    app.frame();
    try expect(app.tester.hasText("New room in Garden"));
}

test "a room is created in a Space, and existing ones are added" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try addSpace(&app);
    try app.click("G");
    try app.clickLabel("Create or join a room");
    try app.click("New room in this Space");
    try app.waitText("New room in Garden");
    t.typeText("Greenhouse");
    app.frame();
    try app.click("Create in this Space");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            const spaces = x.state.workspace.worker.rooms.spaces;
            return spaces.len > 0 and spaces[0].children.len == 1;
        }
    }.ready);
    const body = try lastBody(&app, "createRoom");
    for ([_]Text{ "\"name\":\"Greenhouse\"", "\"join_rule\":\"restricted\"", "\"room_id\":\"" ++ space ++ "\"", "m.space.parent" }) |part| try expect(std.mem.find(u8, body, part) != null);
    try expectEqualStrings("{\"via\":[\"matrix.test\"]}", try lastBody(&app, "PUT " ++ child_path));
    // The new room opens, and the dialog is gone.
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return !x.state.workspace.create.is_open;
        }
    }.ready);
    try expect(app.state.workspace.main_view == .timeline and std.mem.startsWith(u8, app.state.workspace.selected.?, "!created"));

    try app.clickLabel("Create or join a room");
    try app.click("Add an existing room");
    try app.click("Add");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.worker.rooms.spaces[0].children.len == 2 and x.state.workspace.create.running == null;
        }
    }.ready);
    try app.click("Add");
    try wait(&app, isLinked);
}

test "people are invited to a Space, whose settings are its own" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    try addSpace(&app);
    const button = labelled(&app, "Garden").?;
    app.tester.secondaryClick(button.x + 5, button.y + 5);
    app.frame();
    try app.click("Invite people");
    try app.waitText("Name or @user:server");
    // Who is known comes first, and the user is not among them.
    try expect(labelled(&app, "Invite Robert") != null and labelled(&app, "Invite alice") == null);
    app.state.workspace.invite.search.query.set("no id");
    app.frame();
    try expect(labelled(&app, "Invite no id") == null and labelled(&app, "Invite Robert") == null);
    try expectEqual(0, app.hub.count("/invite"));
    app.state.workspace.invite.search.query.set("@dave:elsewhere.test");
    app.frame();
    // A refusal is told where it was tried, and it can be tried again.
    app.hub.fault = .{ .match = "/invite", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
    try app.clickLabel("Invite dave");
    try app.waitText("Could not invite them: not allowed");
    app.hub.fault = null;
    try app.clickLabel("Invite dave");
    try app.waitText("Invited");
    try expect(!app.tester.containsText("Could not invite"));
    // It stays open for the next one.
    try expect(app.state.workspace.invite.room != null and labelled(&app, "Invite dave") == null);
    try expectEqual(2, app.hub.count("POST " ++ rooms_path ++ "%21space%3Amatrix.test/invite"));
    const ws = &app.state.workspace;
    // It is over the conversation, which is still there.
    try app.clickLabel("Close (Escape)");
    try expect(ws.main_view == .timeline and ws.space_id == null and ws.managed_id == null);

    // The page of the Space stays behind its settings too. The panel has a tab of that name.
    ws.side_panel_open = false;
    app.frame();
    app.tester.secondaryClick(button.x + 5, button.y + 5);
    app.frame();
    try app.click("Details");
    try app.clickLabel("Space settings");
    try app.waitText("Members and roles");
    app.escape();
    try expect(ws.main_view == .space_overview and ws.managed_id == null);
    try expectEqualStrings(space, ws.space_id.?);

    // Once the Space is gone, its settings do not turn into those of a room.
    try app.clickLabel("Space settings");
    try app.waitText("Members and roles");
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.left = space;
    }
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return !hasSpace(x);
        }
    }.ready);
    app.frame();
    try expect(ws.managed_id == null and ws.space_id == null and !app.tester.hasText("Members and roles"));
}

test "the settings of a room that is not open leave the open one and its draft alone" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.hub.setState(other, "m.room.create", "", alice, "{\"room_version\":\"11\"}");
    try app.hub.setState(other, "m.room.power_levels", "", alice, "{\"users\":{\"" ++ alice ++ "\":100}}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.waitText("Aardvark");
    ws.draftFor(room).?.set("half a sentence");
    ws.side_panel_tab = .details;
    for ([_]ui.Rect{ .{ .w = 1160, .h = 1400 }, .{ .w = 700, .h = 900 } }) |size| {
        t.resize(size.w, size.h);
        // A narrow window shows the list or the room.
        ws.show_room = size.w > 780;
        app.frame();
        try menu(&app, "Aardvark");
        // The panel has a heading of that name.
        try app.clickLabel("Room settings");
        try app.waitText("Topic");
        try expectEqualStrings(other, ws.managed_id.?);
        try expectEqualStrings(room, ws.selected.?);
        ws.moderation.name.set("Anteater");
        app.frame();
        // The panel behind has no second field for it.
        var fields: usize = 0;
        for (t.ctx.nodes.items) |node| {
            if (node.content == .text and std.mem.eql(u8, node.content.text.str, "Save name")) fields += 1;
        }
        try expectEqual(1, fields);
        app.escape();
        app.escape();
        try expect(ws.managed_id == null and ws.show_room == (size.w > 780));
        try expectEqualStrings(room, ws.selected.?);
        try expectEqualStrings("half a sentence", ws.draftFor(room).?.text());
    }
    // What is saved goes to the other room.
    ws.manage(other, .general);
    app.frame();
    try app.waitText("Topic");
    ws.moderation.name.set("Anteater");
    app.frame();
    try app.click("Save name");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return std.mem.eql(u8, x.state.workspace.moderation.state().?.name, "Anteater");
        }
    }.ready);
    try expectEqual(1, app.hub.count("PUT " ++ rooms_path ++ "%21other%3Amatrix.test/state/m.room.name"));
    try expectEqual(0, app.hub.count("PUT " ++ rooms_path ++ "%21room%3Amatrix.test/state/"));
}

test "the overview of a Space tells about it and its rooms" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    try addSpace(&app);
    try app.hub.setState(space, "m.room.topic", "", alice, "{\"topic\":\"Everything that grows\"}");
    try app.hub.setState(space, "m.room.canonical_alias", "", alice, "{\"alias\":\"#garden:matrix.test\"}");
    try app.hub.setState(space, "m.space.child", other, alice, "{\"via\":[\"matrix.test\"]}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.hub.setState(other, "m.room.topic", "", alice, "{\"topic\":\"Ants\"}");
    try app.hub.setState(other, "m.room.join_rules", "", alice, "{\"join_rule\":\"public\"}");
    try wait(&app, isLinked);
    try app.click("G");
    try app.clickLabel("Space overview");
    try app.waitText("Everything that grows");
    for ([_]Text{ "#garden:matrix.test", "Ants", "Public" }) |text| try app.waitText(text);

    // Nothing of one Space is left in the dialog of another.
    const create = &app.state.workspace.create;
    try app.clickLabel("Create or join a room");
    try app.click("New room in this Space");
    create.name.set("Draft");
    create.access = .public;
    app.escape();
    create.open(&t.ctx, .room, "!elsewhere:matrix.test");
    try expectEqualStrings("", create.name.text());
    try expectEqual(.spaces, create.access);
    // It is no Space of the user, so there is nothing to show.
    app.frame();
    try expect(!create.is_open);

    // A menu that could not change the Space says so where the user is.
    try expect(labelled(&app, "Room actions") == null);
    const row = labelled(&app, "Open Aardvark").?;
    t.secondaryClick(row.x + 5, row.y + 5);
    app.frame();
    app.hub.fault = .{ .match = child_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    try app.click("Spaces");
    try app.click("Remove from Garden");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.action_notice != null;
        }
    }.ready);
    try app.waitText("Action failed: not allowed");
}

test "a room is opened to the members of its Space, and gets an address nobody else has" {
    var app: App = undefined;
    try app.start(alice, "{\"users\":{\"" ++ alice ++ "\":100}}");
    defer app.deinit();
    try addSpace(&app);
    try app.hub.setState(space, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"]}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.worker.rooms.spaces[0].children.len == 1;
        }
    }.ready);
    app.state.workspace.side_panel_tab = .details;
    app.frame();
    try app.click("Members and access");
    try app.waitText("Space members");
    try app.click("Space members");
    try app.click("Confirm");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            const st = x.state.workspace.moderation.state() orelse return false;
            return st.join_rule == .restricted;
        }
    }.ready);
    try expectEqualStrings("{\"join_rule\":\"restricted\",\"allow\":[{\"type\":\"m.room_membership\",\"room_id\":\"" ++ space ++ "\"}]}", try lastBody(&app, "state/m.room.join_rules"));

    try app.hub.aliases.put(app.hub.arena.allocator(), "#taken:matrix.test", other);
    app.state.workspace.moderation.address.set("taken");
    app.frame();
    try app.click("Save address");
    try app.waitText("Could not set the address: another room has this address");
    // Only the own server gives out addresses, and not one without a name.
    for ([_]Text{ "#lobby:evil-matrix.test", "#", "#:matrix.test" }) |address| {
        app.state.workspace.moderation.address.set(address);
        app.frame();
        try app.click("Save address");
        try app.waitText("Could not set the address: the server did not understand it");
    }
    try expectEqual(0, app.hub.count("PUT /_matrix/client/v3/directory/room/%23lobby") + app.hub.count("directory/room/%23%3A"));
    app.state.workspace.moderation.address.set("#lobby:matrix.test");
    app.frame();
    try app.click("Save address");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return std.mem.eql(u8, x.state.workspace.moderation.state().?.address, "#lobby:matrix.test");
        }
    }.ready);
}

fn lastBody(app: *App, part: Text) !Text {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    var index = app.hub.log.items.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.find(u8, app.hub.log.items[index], part) != null) return app.hub.bodies.items[index];
    }
    return error.NoRequest;
}

const orchard = "!orchard:matrix.test";

fn inviteToOrchard(app: *App) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.invites.append(app.hub.arena.allocator(), .{
            .room = orchard,
            .sender = bob,
            .user = alice,
            .is_direct = false,
            .state =
            \\[{"type":"m.room.create","state_key":"","sender":"@bob:matrix.test","content":{"type":"m.space","room_version":"11"}},
            \\ {"type":"m.room.name","state_key":"","sender":"@bob:matrix.test","content":{"name":"Orchard"}},
            \\ {"type":"m.room.topic","state_key":"","sender":"@bob:matrix.test","content":{"topic":"Apples and pears"}},
            \\ {"type":"m.room.join_rules","state_key":"","sender":"@bob:matrix.test","content":{"join_rule":"invite"}},
            \\ {"type":"m.room.member","state_key":"@bob:matrix.test","sender":"@bob:matrix.test","content":{"membership":"join","displayname":"Robert"}}]
            ,
        });
    }
    // The next sync brings it.
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    try waitLabel(app, "Invite to Orchard");
}

test "an invite to a Space is on the rail with a mark, and its page tells of it, declines and accepts" {
    for ([_]bool{ false, true }) |accepts| {
        var app: App = undefined;
        try app.start(alice, "{}");
        defer app.deinit();
        const t = &app.tester;
        const ws = &app.state.workspace;
        try inviteToOrchard(&app);
        const invite = ws.worker.rooms.invites[0];
        try expect(invite.is_space and !invite.is_direct and invite.is_public == false);
        // Not among the rooms of the list, which has the others.
        try expect(t.hasText("!") and !t.hasText("Invites") and labelled(&app, "Invite to Orchard").?.x < 56);

        try app.clickLabel("Invite to Orchard");
        try expectEqual(.invite, ws.main_view);
        for ([_]Text{ "Robert invites you", bob, "Orchard", "Private Space", "Apples and pears" }) |text| {
            if (!t.hasText(text)) std.debug.print("missing: {s}\n", .{text});
            try expect(t.hasText(text));
        }
        const decline = labelled(&app, "Decline").?;
        const accept = labelled(&app, "Accept").?;
        try expect(decline.x < accept.x and decline.y == accept.y and decline.w == accept.w);

        // What the sync after joining brings.
        try app.hub.setState(orchard, "m.room.create", "", bob, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
        try app.hub.setState(orchard, "m.room.name", "", bob, "{\"name\":\"Orchard\"}");
        try app.clickLabel(if (accepts) "Accept" else "Decline");
        if (!accepts) {
            try wait(&app, struct {
                fn ready(x: *App) bool {
                    return x.hub.count("/rooms/%21orchard%3Amatrix.test/leave") == 1;
                }
            }.ready);
            continue;
        }
        try wait(&app, struct {
            fn ready(x: *App) bool {
                return x.hub.count("/join/%21orchard%3Amatrix.test") == 1;
            }
        }.ready);
        // It opens once it is there, and the mark is gone.
        try wait(&app, struct {
            fn ready(x: *App) bool {
                return std.mem.eql(u8, x.state.workspace.space_id orelse "", orchard);
            }
        }.ready);
        try expectEqual(.space_overview, ws.main_view);
        try expect(labelled(&app, "Invite to Orchard") == null);
    }
}

test "in a narrow window an invite to a Space is in the list, and its page fits" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try inviteToOrchard(&app);
    t.resize(375, 640);
    ws.show_room = false;
    app.frame();
    try app.clickLabel("Show the invite to Orchard");
    try expectEqual(.invite, ws.main_view);
    for ([_]Text{ "Decline", "Accept" }) |label| {
        const rect = labelled(&app, label) orelse return error.MissingButton;
        try expect(rect.x >= 0 and rect.x + rect.w <= 375);
    }
    app.escape();
    try expectEqual(.timeline, ws.main_view);
}

test "Home has the people and rooms of the user, the last one that was open first, and ways to start" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    app.state.workspace.side_panel_open = false;
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Zebra\"}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.waitText("Aardvark");
    try app.waitText("Zebra");
    const card = struct {
        fn of(x: *App, text: Text) ?ui.Rect {
            for (x.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, text)) {
                const rect = x.tester.ctx.rects.get(item.id) orelse continue;
                if (rect.x > 330) return rect;
            };
            return null;
        }
    }.of;
    for ([_]Text{ room, other }, [_]Text{ "Zebra", "Aardvark" }, [_]Text{ "Aardvark", "Zebra" }) |id, first, second| {
        ws.pending_select = try std.heap.c_allocator.dupe(u8, id);
        ws.main_view = .timeline;
        app.frame();
        app.frame();
        ws.main_view = .home;
        app.frame();
        try expect(t.hasText("Recent rooms"));
        const x = card(&app, first) orelse return error.MissingCard;
        const y = card(&app, second) orelse return error.MissingCard;
        try expect(x.y < y.y or x.y == y.y and x.x < y.x);
    }
    // Side by side, with the icon over the words.
    const starts = [_]Text{ "Send a direct message", "Explore public rooms", "Create a room" };
    for (starts[0 .. starts.len - 1], starts[1..]) |left, right| {
        try expectEqual(card(&app, left).?.y, card(&app, right).?.y);
        try expect(card(&app, left).?.x < card(&app, right).?.x);
    }
    try app.clickLabel("Send a direct message");
    try expect(ws.new_message.is_open);
    app.escape();
    try app.clickLabel("Create a room");
    try expect(ws.create.is_open and ws.create.kind == .room);
    app.escape();
    try app.clickLabel("Explore public rooms");
    try expectEqual(.space_overview, ws.main_view);
}

test "sub-spaces show as collapsible categories in the sidebar, keep their order, and can fold and navigate back" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    const team_space = "!team:matrix.test";
    const cda_space = "!cda:matrix.test";
    const board_room = "!board:matrix.test";
    try addSpace(&app);
    try addSpaceWith(&app, team_space, "{\"name\":\"Team\"}", &.{other});
    try addSpaceWith(&app, cda_space, "{\"name\":\"CDA\"}", &.{board_room});
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Lobby\"}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Chat\"}");
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = board_room, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(board_room, "m.room.create", "", alice, "{\"room_version\":\"11\"}");
    try app.hub.setState(board_room, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(board_room, "m.room.name", "", alice, "{\"name\":\"Board\"}");
    try app.hub.setState(space, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"],\"order\":\"a\"}");
    try app.hub.setState(space, "m.space.child", team_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"b\"}");
    try app.hub.setState(space, "m.space.child", cda_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"c\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, space) and s.children.len == 3 and s.reachable.len >= 5) return true;
            }
            return false;
        }
    }.ready);

    const sidebarText = struct {
        fn find(tester: *ui.Tester, text: Text) ?ui.Rect {
            for (tester.ctx.nodes.items) |node| {
                if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
                const rect = tester.ctx.rects.get(node.id) orelse continue;
                if (rect.x < 330) return rect;
            }
            return null;
        }
    }.find;

    // Open Garden: direct room under Rooms, then Team and CDA as ordered sub-space categories.
    try app.click("G");
    const team_heading = labelled(&app, "Fold Team, 1") orelse return error.MissingSubSpace;
    const cda_heading = labelled(&app, "Fold CDA, 1") orelse return error.MissingSubSpace;
    const lobby_row = sidebarText(t, "Lobby") orelse return error.MissingRoom;
    const chat_row = sidebarText(t, "Chat") orelse return error.MissingRoom;
    const board_row = sidebarText(t, "Board") orelse return error.MissingRoom;
    try expect(lobby_row.y < team_heading.y);
    try expect(team_heading.y < chat_row.y);
    try expect(chat_row.y < cda_heading.y);
    try expect(cda_heading.y < board_row.y);

    // Folding Team hides Chat while keeping Board visible; filtering still reveals Chat.
    try app.clickLabel("Fold Team, 1");
    try expect(labelled(&app, "Show Team, 1") != null);
    try expect(sidebarText(t, "Chat") == null);
    try expect(sidebarText(t, "Board") != null);
    ws.query.set("Chat");
    app.frame();
    try expect(sidebarText(t, "Chat") != null);
    ws.query.set("");
    app.frame();
    try expect(sidebarText(t, "Chat") == null);
    try app.clickLabel("Show Team, 1");
    try expect(sidebarText(t, "Chat") != null);

    // The category "+" button opens the full CreateMenu for that sub-space (rooms, voice/video rooms, sub-spaces, etc.).
    try app.clickLabel("Create or join in Team");
    try expect(t.hasText("New room in this Space") and t.hasText("New voice and video room in this Space") and t.hasText("New sub-space in this Space"));
    try app.click("New voice and video room in this Space");
    try expect(ws.create.is_open and ws.create.kind == .call);
    try expectEqualStrings(team_space, ws.create.space.?);
    app.escape();

    // Right-clicking a sub-space category opens its Space menu, and drilling in offers Back to Garden.
    const heading = labelled(&app, "Fold Team, 1").?;
    t.secondaryClick(heading.x + 5, heading.y + 5);
    app.frame();
    try app.click("Open");
    try expectEqualStrings(team_space, ws.space_id.?);
    try expect(labelled(&app, "Back to Garden") != null);
    try app.clickLabel("Back to Garden");
    try expectEqualStrings(space, ws.space_id.?);
    try expect(labelled(&app, "Back to Garden") == null);
}

test "a sub-space can be created inside a Space and an existing Space can be linked without cycles" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    const extra_space = "!extra:matrix.test";
    try addSpace(&app);
    try addSpaceWith(&app, extra_space, "{\"name\":\"Extra\"}", &.{});
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.worker.rooms.spaces.len == 2;
        }
    }.ready);

    // Create a new sub-space inside Garden.
    try app.click("G");
    try app.clickLabel("Create or join");
    try app.click("New sub-space in this Space");
    try expect(ws.create.is_open and ws.create.kind == .space);
    try expectEqual(.spaces, ws.create.access);
    try expect(t.hasText("New sub-space in Garden"));
    ws.create.name.set("SubTeam");
    app.frame();
    try app.click("Create sub-space");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, space) and s.children.len == 1) return !x.state.workspace.create.is_open;
            }
            return false;
        }
    }.ready);
    const body = try lastBody(&app, "/createRoom");
    for ([_]Text{ "\"name\":\"SubTeam\"", "\"type\":\"m.space\"", "\"m.space.parent\"", "\"join_rule\":\"restricted\"" }) |part| {
        try expect(std.mem.find(u8, body, part) != null);
    }
    try expectEqual(1, app.hub.count("PUT " ++ child_path));

    const addButtons = struct {
        fn count(tester: *ui.Tester) usize {
            var n: usize = 0;
            for (tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, "Add")) {
                n += 1;
            };
            return n;
        }
    }.count;

    // Return to Garden and link Extra as an existing sub-space.
    try app.clickLabel("Back to Garden");
    try app.clickLabel("Create or join");
    try app.click("Add an existing Space");
    try expect(ws.create.is_open and ws.create.kind == .add_spaces);
    try expect(t.hasText("Add Spaces to Garden") and t.hasText("Extra"));
    // Only Extra can be added; Garden itself and already-linked SubTeam are excluded.
    try expectEqual(1, addButtons(t));
    try app.click("Add");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, space) and s.children.len == 2) return true;
            }
            return false;
        }
    }.ready);
    try expect(t.hasText("No other Spaces can be added here."));
    try app.click("Done");
    try expect(!ws.create.is_open);

    // Cycle prevention: Garden cannot be added inside Extra because Extra is under Garden,
    // so only sibling SubTeam is offered (1 button, not 2).
    ws.create.open(&t.ctx, .add_spaces, extra_space);
    app.frame();
    try expect(t.hasText("Add Spaces to Extra"));
    try expectEqual(1, addButtons(t));
    app.escape();

    // Failed sub-space linking surfaces its notice on the Space overview screen.
    try app.clickLabel("Create or join");
    try app.click("New sub-space in this Space");
    ws.create.name.set("Detached");
    app.frame();
    app.hub.fault = .{ .match = "m.space.child", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    try app.click("Create sub-space");
    try app.waitText("Could not add this Space to its parent Space: not allowed. Add it from the menu of the Space.");
}

test "deep sub-space chain past eight levels prevents cycles in both Create and RoomMenu, and RoomMenu can unlink" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    const ids = [_]Text{
        "!s0:matrix.test", "!s1:matrix.test", "!s2:matrix.test", "!s3:matrix.test", "!s4:matrix.test",
        "!s5:matrix.test", "!s6:matrix.test", "!s7:matrix.test", "!s8:matrix.test", "!s9:matrix.test",
    };
    const names = [_]Text{
        "{\"name\":\"Chain0\"}", "{\"name\":\"Chain1\"}", "{\"name\":\"Chain2\"}", "{\"name\":\"Chain3\"}", "{\"name\":\"Chain4\"}",
        "{\"name\":\"Chain5\"}", "{\"name\":\"Chain6\"}", "{\"name\":\"Chain7\"}", "{\"name\":\"Chain8\"}", "{\"name\":\"Chain9\"}",
    };
    for (ids, names, 0..) |id, name, i| {
        const children: []const Text = if (i + 1 < ids.len) &.{ids[i + 1]} else &.{};
        try addSpaceWith(&app, id, name, children);
    }
    try wait(&app, struct {
        fn ready(x: *App) bool {
            const spaces = x.state.workspace.worker.rooms.spaces;
            if (spaces.len != 10) return false;
            for (spaces) |s| {
                if (std.mem.eql(u8, s.id, "!s0:matrix.test") and s.children.len == 1) return true;
            }
            return false;
        }
    }.ready);

    // Depth 9 exceeds Inbox's max_space_depth=8 walk, yet reachesSpace detects the ancestry.
    const spaces = ws.worker.rooms.spaces;
    try expect(@import("Inbox.zig").Space.reachesSpace(spaces, ids[0], ids[9]));
    try expect(!@import("Inbox.zig").Space.reachesSpace(spaces, ids[9], ids[0]));

    // Create.add_spaces on Chain9 must exclude all 9 ancestors (0 eligible Spaces).
    ws.create.open(&t.ctx, .add_spaces, ids[9]);
    app.frame();
    try expect(t.hasText("Add Spaces to Chain9"));
    try expect(t.hasText("No other Spaces can be added here."));
    app.escape();

    // RoomMenu.spaces on Chain0 must not offer Chain9 as a parent (would form a 10-node cycle).
    ws.room_menu.open(&t.ctx, ids[0]);
    app.frame();
    try expect(labelled(&app, "Spaces") == null);
    app.escape();

    // RoomMenu.spaces on Chain1 offers removing it from Chain0 and sends an empty m.space.child.
    ws.room_menu.open(&t.ctx, ids[1]);
    app.frame();
    try app.click("Spaces");
    try expect(labelled(&app, "Remove from Chain0") != null);
    try expect(labelled(&app, "Add to Chain9") == null);
    try app.click("Remove from Chain0");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.hub.count("PUT " ++ rooms_path ++ "%21s0%3Amatrix.test/state/m.space.child/%21s1%3Amatrix.test") == 1;
        }
    }.ready);
}

test "sub-space categories support keyboard fold skipping, unread rollups, empty categories, shared rooms, persisted folds and second-parent back navigation" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    const parent_a = "!parenta:matrix.test";
    const parent_b = "!parentb:matrix.test";
    const team_space = "!team:matrix.test";
    const cda_space = "!cda:matrix.test";
    const empty_space = "!archive:matrix.test";
    const deep_space = "!deep:matrix.test";
    const board_room = "!board:matrix.test";

    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = board_room, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(board_room, "m.room.create", "", alice, "{\"room_version\":\"11\"}");
    try app.hub.setState(board_room, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(board_room, "m.room.name", "", alice, "{\"name\":\"Board\"}");
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Lobby\"}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Chat\"}");

    // Shared room `other` ("Chat") is in both Team and CDA; Team owns it first so it appears once.
    try addSpaceWith(&app, deep_space, "{\"name\":\"Deep\"}", &.{});
    try addSpaceWith(&app, team_space, "{\"name\":\"Team\"}", &.{ other, deep_space });
    try addSpaceWith(&app, cda_space, "{\"name\":\"CDA\"}", &.{ other, board_room });
    try addSpaceWith(&app, empty_space, "{\"name\":\"Archive\"}", &.{});
    try addSpaceWith(&app, parent_a, "{\"name\":\"ParentA\"}", &.{});
    try addSpaceWith(&app, parent_b, "{\"name\":\"ParentB\"}", &.{team_space});
    try app.hub.setState(parent_a, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"],\"order\":\"a\"}");
    try app.hub.setState(parent_a, "m.space.child", team_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"b\"}");
    try app.hub.setState(parent_a, "m.space.child", cda_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"c\"}");
    try app.hub.setState(parent_a, "m.space.child", empty_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"d\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            if (x.state.workspace.worker.rooms.spaces.len != 6) return false;
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, "!parenta:matrix.test") and s.children.len == 4 and s.reachable.len >= 7) return true;
            }
            return false;
        }
    }.ready);

    // Open ParentA: shared room Chat appears once (under Team), empty Archive shows "No rooms yet".
    try app.clickLabel("ParentA");
    try expect(labelled(&app, "Fold Team, 1") != null);
    try expect(labelled(&app, "Fold CDA, 1") != null);
    try expect(labelled(&app, "Fold Archive, 0") != null);
    try expect(t.hasText("No rooms yet"));
    var chat_count: usize = 0;
    for (t.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.eql(u8, node.content.text.str, "Chat")) {
            if (t.ctx.rects.get(node.id)) |r| if (r.x < 330) {
                chat_count += 1;
            };
        }
    }
    try expectEqual(1, chat_count);

    // While filtering, empty Archive disappears and Team heading does not advertise a Fold button.
    ws.query.set("Chat");
    app.frame();
    try expect(labelled(&app, "Fold Team, 1") == null);
    try expect(labelled(&app, "Team, 1") != null);
    try expect(labelled(&app, "Fold Archive, 0") == null and labelled(&app, "Archive, 0") == null);
    ws.query.set("");
    app.frame();

    // Fold Team and verify fold persists through settings round-trip (choices/valid/choose).
    try app.clickLabel("Fold Team, 1");
    try expect(ws.settings.sections.isFoldedSubSpace(team_space));
    const saved = ws.settings.choices();
    ws.settings.choose(saved);
    app.frame();
    try expect(ws.settings.sections.isFoldedSubSpace(team_space));

    // Deliver unread messages into Chat while Team is folded: folded heading exposes rollup.
    ws.pending_select = try std.heap.c_allocator.dupe(u8, room);
    app.frame();
    app.frame();
    app.hub.unread = .{ .room = other, .count = 2 };
    try app.hub.receiveMessage(other, bob, "{\"msgtype\":\"m.text\",\"body\":\"news in team\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |r| {
                if (std.mem.eql(u8, r.id, other) and r.notification_count == 2) return true;
            }
            return false;
        }
    }.ready);
    app.frame();
    try expect(labelled(&app, "Show Team, 1, 2 new") != null);
    try expect(t.hasText("2 new"));

    // Alt+Down from Lobby skips folded Team's Chat and jumps to Board; Alt+Shift+Down jumps to unread Chat.
    _ = t.shortcut(.{ .key = ui.Shortcut.down, .alt = true });
    app.frame();
    app.frame();
    try expectEqualStrings(board_room, ws.selected.?);
    _ = t.shortcut(.{ .key = ui.Shortcut.down, .alt = true, .shift = true });
    app.frame();
    app.frame();
    try expectEqualStrings(other, ws.selected.?);

    // Switching parents directly must clear prior trail: ParentA -> Team -> ParentB -> Team -> Back goes to ParentB.
    const team_in_a = labelled(&app, "Show Team, 1, 2 new") orelse labelled(&app, "Show Team, 1") orelse return error.MissingSubSpace;
    t.secondaryClick(team_in_a.x + 5, team_in_a.y + 5);
    app.frame();
    try app.click("Open");
    try expectEqualStrings(team_space, ws.space_id.?);
    try expect(labelled(&app, "Back to ParentA") != null);

    // Nested back navigation: switch directly to ParentB, then Team -> Deep -> Back to Team still remembers Back to ParentB.
    try app.clickLabel("ParentB");
    try expectEqualStrings(parent_b, ws.space_id.?);
    const team_in_b = labelled(&app, "Show Team, 1, 2 new") orelse labelled(&app, "Show Team, 1") orelse return error.MissingSubSpace;
    t.secondaryClick(team_in_b.x + 5, team_in_b.y + 5);
    app.frame();
    try app.click("Open");
    try expectEqualStrings(team_space, ws.space_id.?);
    try expect(labelled(&app, "Back to ParentB") != null);
    try expect(labelled(&app, "Back to ParentA") == null);
    const deep_in_team = labelled(&app, "Fold Deep, 0") orelse return error.MissingSubSpace;
    t.secondaryClick(deep_in_team.x + 5, deep_in_team.y + 5);
    app.frame();
    try app.click("Open");
    try expectEqualStrings(deep_space, ws.space_id.?);
    try expect(labelled(&app, "Back to Team") != null);
    try app.clickLabel("Back to Team");
    try expectEqualStrings(team_space, ws.space_id.?);
    try expect(labelled(&app, "Back to ParentB") != null);
    try expect(labelled(&app, "Back to ParentA") == null);
    try app.clickLabel("Back to ParentB");
    try expectEqualStrings(parent_b, ws.space_id.?);
    try expect(labelled(&app, "Back to Team") == null);

    // If ParentB unlinks Team while navigated from ParentB, parentSpace validates and falls back to ParentA.
    const team_in_b2 = labelled(&app, "Show Team, 1, 2 new") orelse labelled(&app, "Show Team, 1") orelse return error.MissingSubSpace;
    t.secondaryClick(team_in_b2.x + 5, team_in_b2.y + 5);
    app.frame();
    try app.click("Open");
    try expect(labelled(&app, "Back to ParentB") != null);
    try app.hub.setState(parent_b, "m.space.child", team_space, alice, "{}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, "!parentb:matrix.test") and s.children.len == 0) return true;
            }
            return false;
        }
    }.ready);
    app.frame();
    try expect(labelled(&app, "Back to ParentA") != null);
}

test "personal sections act as symlinks inside Spaces with sub-spaces, rooms can drag between sub-spaces, and SpaceOverview indents the tree" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    const team_space = "!team:matrix.test";
    const cda_space = "!cda:matrix.test";
    const board_room = "!board:matrix.test";
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = board_room, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(board_room, "m.room.create", "", alice, "{\"room_version\":\"11\"}");
    try app.hub.setState(board_room, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(board_room, "m.room.name", "", alice, "{\"name\":\"Board\"}");
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Lobby\"}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Chat\"}");
    try addSpace(&app);
    try addSpaceWith(&app, team_space, "{\"name\":\"Team\"}", &.{other});
    try addSpaceWith(&app, cda_space, "{\"name\":\"CDA\"}", &.{board_room});
    try app.hub.setState(space, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"],\"order\":\"a\"}");
    try app.hub.setState(space, "m.space.child", team_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"b\"}");
    try app.hub.setState(space, "m.space.child", cda_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"c\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, space) and s.children.len == 3 and s.reachable.len >= 5) return true;
            }
            return false;
        }
    }.ready);

    try app.click("G");
    const countSidebar = struct {
        fn of(tester: *ui.Tester, text: Text) usize {
            var n: usize = 0;
            for (tester.ctx.nodes.items) |node| {
                if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
                const rect = tester.ctx.rects.get(node.id) orelse continue;
                if (rect.x < 330) n += 1;
            }
            return n;
        }
    }.of;
    const sidebarRect = struct {
        fn of(tester: *ui.Tester, text: Text) ?ui.Rect {
            for (tester.ctx.nodes.items) |node| {
                if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
                const rect = tester.ctx.rects.get(node.id) orelse continue;
                if (rect.x < 330) return rect;
            }
            return null;
        }
    }.of;

    const sidebarRectAfter = struct {
        fn of(tester: *ui.Tester, text: Text, min_y: f32) ?ui.Rect {
            for (tester.ctx.nodes.items) |node| {
                if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
                const rect = tester.ctx.rects.get(node.id) orelse continue;
                if (rect.x < 330 and rect.y > min_y) return rect;
            }
            return null;
        }
    }.of;
    const dragBetween = struct {
        fn run(tester: *ui.Tester, from: ui.Rect, to: ui.Rect) void {
            tester.moveTo(from.x + 10, from.y + 8);
            tester.down(from.x + 10, from.y + 8);
            tester.settle(0.05);
            tester.move(from.x + 10, from.y + 18);
            tester.settle(0.05);
            tester.move(to.x + 20, to.y + 10);
            tester.settle(0.05);
            tester.up();
            tester.settle(0.05);
        }
    }.run;

    // Empty private sections are hidden inside the Space.
    try expect(sidebarRect(t, "Favourites") == null and sidebarRect(t, "Low priority") == null);

    // Favouriting Chat shows it in Favourites AND keeps it in Team (symlink behavior).
    try menu(&app, "Chat");
    try app.click("Favourited");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.id, other) and r.favourite) return true;
            return false;
        }
    }.ready);
    app.frame();
    try expect(sidebarRect(t, "Favourites") != null);
    try expectEqual(2, countSidebar(t, "Chat"));
    try expect(labelled(&app, "Fold Team, 1") != null);

    // Low priority also acts as a symlink without removing Board from CDA.
    try menu(&app, "Board");
    try app.click("Low priority");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.id, board_room) and r.low_priority) return true;
            return false;
        }
    }.ready);
    app.frame();
    try expect(sidebarRect(t, "Low priority") != null);
    try expectEqual(2, countSidebar(t, "Board"));
    try expect(labelled(&app, "Fold CDA, 1") != null);

    // Alt+Down navigates across symlinked rooms without trapping in a cycle: Chat -> Lobby -> Board -> Chat.
    try app.open(other);
    app.frame();
    try expectEqualStrings(other, ws.selected.?);
    for ([_]Text{ room, board_room, other }) |expected| {
        _ = t.shortcut(.{ .key = ui.Shortcut.down, .alt = true });
        app.frame();
        app.frame();
        try expectEqualStrings(expected, ws.selected.?);
    }

    // Add a third sub-space (Ops) and also link Chat into Ops to verify multi-Space memberships are preserved.
    const ops_space = "!ops:matrix.test";
    try addSpaceWith(&app, ops_space, "{\"name\":\"Ops\"}", &.{other});
    try app.hub.setState(space, "m.space.child", ops_space, alice, "{\"via\":[\"matrix.test\"],\"order\":\"d\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, ops_space) and s.lists(other)) return true;
            }
            return false;
        }
    }.ready);
    app.frame();

    // If linking into CDA is in flight, UI updates optimistically at once; if it fails, it rolls
    // back to Team and Team is NOT unlinked.
    const team_rect_fail = labelled(&app, "Fold Team, 1") orelse return error.MissingSubSpace;
    const chat_in_team_fail = sidebarRectAfter(t, "Chat", team_rect_fail.y) orelse return error.MissingRoom;
    const cda_rect_fail = labelled(&app, "Fold CDA, 1") orelse return error.MissingSubSpace;
    {
        app.hub.mutex.lockUncancelable(io);
        app.hub.hold_target = "%21cda%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test";
        app.hub.hold_request.store(true, .release);
        app.hub.fault = .{
            .match = "PUT " ++ rooms_path ++ "%21cda%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test",
            .status = "403 Forbidden",
            .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"denied\"}",
        };
        app.hub.mutex.unlock(io);
    }
    defer app.hub.hold_request.store(false, .release);
    dragBetween(t, chat_in_team_fail, cda_rect_fail);
    app.frame();
    // Optimistic UI moves Chat to CDA immediately while the request is still in flight.
    try expect(labelled(&app, "Fold Team, 0") != null);
    try expect(labelled(&app, "Fold CDA, 2") != null);
    app.hub.hold_request.store(false, .release);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.hub.count("PUT " ++ rooms_path ++ "%21cda%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test") == 1 and
                x.state.workspace.pending_unlinks.count() == 0 and
                labelled(x, "Fold Team, 1") != null and
                labelled(x, "Fold CDA, 1") != null;
        }
    }.ready);
    try expectEqual(0, app.hub.count("PUT " ++ rooms_path ++ "%21team%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test"));

    // Dragging Team -> CDA and immediately back CDA -> Team while the first move is still in flight
    // cancels the stale Team unlink so Chat stays in Team and is unlinked from CDA.
    {
        app.hub.mutex.lockUncancelable(io);
        app.hub.hold_target = "%21cda%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test";
        app.hub.hold_request.store(true, .release);
        app.hub.mutex.unlock(io);
    }
    const team_bounce = labelled(&app, "Fold Team, 1") orelse return error.MissingSubSpace;
    const chat_bounce_1 = sidebarRectAfter(t, "Chat", team_bounce.y) orelse return error.MissingRoom;
    const cda_bounce = labelled(&app, "Fold CDA, 1") orelse return error.MissingSubSpace;
    dragBetween(t, chat_bounce_1, cda_bounce);
    app.frame();
    const cda_bounce_2 = labelled(&app, "Fold CDA, 2") orelse return error.MissingSubSpace;
    const chat_bounce_2 = sidebarRectAfter(t, "Chat", cda_bounce_2.y) orelse return error.MissingRoom;
    const team_bounce_2 = labelled(&app, "Fold Team, 0") orelse return error.MissingSubSpace;
    dragBetween(t, chat_bounce_2, team_bounce_2);
    app.frame();
    app.hub.hold_request.store(false, .release);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            var in_team = false;
            var in_cda = false;
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, team_space)) in_team = s.lists(other);
                if (std.mem.eql(u8, s.id, cda_space)) in_cda = s.lists(other);
            }
            return x.hub.count("PUT " ++ rooms_path ++ "%21cda%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test") == 3 and
                x.hub.count("PUT " ++ rooms_path ++ "%21team%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test") == 1 and
                x.state.workspace.pending_unlinks.count() == 0 and
                in_team and !in_cda;
        }
    }.ready);
    app.frame();

    // Drag Chat from Team onto CDA: links Chat into CDA, unlinks ONLY Team, and preserves Ops membership.
    const team_rect = labelled(&app, "Fold Team, 1") orelse return error.MissingSubSpace;
    const chat_in_team = sidebarRectAfter(t, "Chat", team_rect.y) orelse return error.MissingRoom;
    const cda_rect = labelled(&app, "Fold CDA, 1") orelse return error.MissingSubSpace;
    dragBetween(t, chat_in_team, cda_rect);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.hub.count("PUT " ++ rooms_path ++ "%21cda%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test") == 4 and
                x.hub.count("PUT " ++ rooms_path ++ "%21team%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test") == 2;
        }
    }.ready);
    try expectEqual(0, app.hub.count("PUT " ++ rooms_path ++ "%21ops%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test"));

    // Wait for sync to deliver both the CDA link and the deferred Team unlink, then drag
    // favourited Chat from CDA onto parent Rooms: moves its Space membership to Org (unlinking
    // CDA) while keeping its Favourite tag intact.
    try wait(&app, struct {
        fn ready(x: *App) bool {
            var in_cda = false;
            var in_team = false;
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, cda_space)) in_cda = s.lists(other);
                if (std.mem.eql(u8, s.id, team_space)) in_team = s.lists(other);
            }
            return in_cda and !in_team and labelled(x, "Fold CDA, 2") != null;
        }
    }.ready);
    const cda_after = labelled(&app, "Fold CDA, 2") orelse return error.MissingSubSpace;
    const chat_in_cda = sidebarRectAfter(t, "Chat", cda_after.y) orelse return error.MissingRoom;
    const rooms_heading = labelled(&app, "Fold Rooms, 1") orelse return error.MissingRoom;

    // If the parent Space is not writable, dragging favourited Chat from CDA onto Rooms is
    // rejected and must NOT strip its personal Favourite tag.
    try app.hub.setState(space, "m.room.power_levels", "", alice, "{\"users\":{\"@alice:matrix.test\":0}}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, space)) return !s.can_add;
            }
            return false;
        }
    }.ready);
    app.frame();
    dragBetween(t, chat_in_cda, rooms_heading);
    app.frame();
    try expectEqual(0, app.hub.count("PUT " ++ rooms_path ++ "%21space%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test"));
    try expectEqual(0, app.hub.count("DELETE /_matrix/client/v3/user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/m.favourite"));

    // Restore write permission on parent Space and verify the move to parent Rooms succeeds.
    try app.hub.setState(space, "m.room.power_levels", "", alice, "{\"users\":{\"@alice:matrix.test\":100}}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.spaces) |s| {
                if (std.mem.eql(u8, s.id, space)) return s.can_add;
            }
            return false;
        }
    }.ready);
    app.frame();
    dragBetween(t, chat_in_cda, rooms_heading);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.hub.count("PUT " ++ rooms_path ++ "%21space%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test") == 1 and
                x.hub.count("PUT " ++ rooms_path ++ "%21cda%3Amatrix.test/state/m.space.child/%21other%3Amatrix.test") == 5;
        }
    }.ready);
    try expectEqual(0, app.hub.count("DELETE /_matrix/client/v3/user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/m.favourite"));

    // Encrypted rooms in the Add-existing-room picker still expose ", Encrypted" to screen readers.
    const vault_room = "!vault:matrix.test";
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = vault_room, .encrypted = true, .members = &.{alice} });
    }
    try app.hub.setState(vault_room, "m.room.create", "", alice, "{\"room_version\":\"11\"}");
    try app.hub.setState(vault_room, "m.room.encryption", "", alice, "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}");
    try app.hub.setState(vault_room, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(vault_room, "m.room.name", "", alice, "{\"name\":\"Vault\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.id, vault_room) and r.encrypted and std.mem.eql(u8, r.title, "Vault")) return true;
            return false;
        }
    }.ready);
    // Clicking one `+` button only marks that button active, not the other `+` buttons.
    const isSelected = struct {
        fn of(tester: *ui.Tester, label: Text) bool {
            for (tester.ctx.a11y_items.items) |item| {
                if (std.mem.eql(u8, item.label, label)) return item.selected;
            }
            return false;
        }
    }.of;
    try app.clickLabel("Create or join in Team");
    try expect(isSelected(t, "Create or join in Team"));
    try expect(!isSelected(t, "Create or join"));
    try expect(!isSelected(t, "Create or join in CDA"));
    try app.click("Add an existing room");
    app.frame();
    try expect(labelled(&app, "Vault, Encrypted") != null);
    try app.click("Done");

    // Space Overview shows nested rooms indented to the right of their parent sub-space and
    // lets sub-space rows collapse and expand their descendants.
    try app.clickLabel("Space overview");
    try app.waitText("Rooms in this Space");
    const mainTextX = struct {
        fn of(tester: *ui.Tester, text: Text) ?f32 {
            for (tester.ctx.nodes.items) |node| {
                if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
                const rect = tester.ctx.rects.get(node.id) orelse continue;
                if (rect.x > 330) return rect.x;
            }
            return null;
        }
    }.of;
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return mainTextX(&x.tester, "Board") != null and mainTextX(&x.tester, "Lobby") != null;
        }
    }.ready);
    const cda_x = mainTextX(t, "CDA") orelse return error.MissingSubSpace;
    const board_x = mainTextX(t, "Board") orelse return error.MissingRoom;
    const lobby_x = mainTextX(t, "Lobby") orelse return error.MissingRoom;
    try expect(board_x > cda_x);
    try expect(lobby_x <= cda_x + 1);

    try app.clickLabel("Collapse CDA");
    app.frame();
    try expect(mainTextX(t, "Board") == null);
    try expect(labelled(&app, "Expand CDA") != null);
    try app.clickLabel("Expand CDA");
    app.frame();
    try expect(mainTextX(t, "Board") != null);
}
