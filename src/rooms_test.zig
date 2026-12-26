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
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = space, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(space, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(space, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(space, "m.room.power_levels", "", alice, "{\"users\":{\"" ++ alice ++ "\":100}}");
    try app.hub.setState(space, "m.room.name", "", alice, "{\"name\":\"Garden\"}");
    try wait(app, hasSpace);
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
    try expect(!t.hasText("Favourites"));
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
    try app.click("Add to favourites");
    // At once, and then from the server.
    try expect(t.hasText("Favourites") and t.findText("Aardvark").?.y < t.findText("Direct messages").?.y);
    try wait(&app, isFavourite);
    try expectEqual(1, app.hub.count("PUT " ++ tag_path));
    // So does Home, where it opens with a click.
    app.state.workspace.main_view = .home;
    app.frame();
    try expect(!t.hasText("Right-click a room and choose Add to favourites to keep it here."));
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
    try app.click("Remove from favourites");
    try expect(!t.hasText("Favourites"));
    try wait(&app, isNoFavourite);
    try expectEqual(1, app.hub.count("DELETE " ++ tag_path));

    // The server refuses, so it goes back.
    app.hub.fault = .{ .match = tag_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    try menu(&app, "Aardvark");
    try app.click("Add to favourites");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.echoes.favourites.items.len == 0;
        }
    }.ready);
    try expect(!t.hasText("Favourites"));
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

test "a Space has a menu too, and can be a favourite" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    try addSpace(&app);
    const button = labelled(&app, "Garden").?;
    app.tester.secondaryClick(button.x + 5, button.y + 5);
    app.frame();
    try expect(app.tester.hasText("Create a room here") and app.tester.hasText("Add an existing room"));
    try app.click("Add to favourites");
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
    try app.click("Create room");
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

    try app.click("Garden");
    try app.click("Add room");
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
    try app.waitText("Send invite");
    app.state.workspace.moderation.invitee.set("no id");
    app.frame();
    try app.click("Send invite");
    try expectEqual(0, app.hub.count("/invite"));
    app.state.workspace.moderation.invitee.set("@dave:elsewhere.test");
    app.frame();
    try app.click("Send invite");
    try app.waitText("Invited");
    try expectEqual(1, app.hub.count("POST " ++ rooms_path ++ "%21space%3Amatrix.test/invite"));
    const ws = &app.state.workspace;
    try app.clickLabel("Back to the Space");
    try expect(ws.main_view == .space_overview);
    try expectEqualStrings(space, ws.space_id.?);

    // Escape goes back there too.
    try app.click("Settings");
    try app.waitText("Members and roles");
    app.escape();
    try expect(ws.main_view == .space_overview and ws.managed_space == null);
    try expectEqualStrings(space, ws.space_id.?);

    // Once the Space is gone, its settings do not turn into those of a room.
    try app.click("Settings");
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
    try expect(ws.main_view == .timeline and ws.managed_space == null);
}

test "the overview of a Space tells about it and its rooms" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    try app.hub.setState(space, "m.room.topic", "", alice, "{\"topic\":\"Everything that grows\"}");
    try app.hub.setState(space, "m.room.canonical_alias", "", alice, "{\"alias\":\"#garden:matrix.test\"}");
    try app.hub.setState(space, "m.space.child", other, alice, "{\"via\":[\"matrix.test\"]}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.hub.setState(other, "m.room.topic", "", alice, "{\"topic\":\"Ants\"}");
    try app.hub.setState(other, "m.room.join_rules", "", alice, "{\"join_rule\":\"public\"}");
    try addSpace(&app);
    try app.click("G");
    try app.waitText("Everything that grows");
    for ([_]Text{ "#garden:matrix.test", "Ants", "Public" }) |text| try expect(t.hasText(text));

    // Nothing of one Space is left in the dialog of another.
    const create = &app.state.workspace.create;
    try app.click("Create room");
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
    const button = labelled(&app, "Room actions").?;
    t.click(button.x + 5, button.y + 5);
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
    try app.click("Save who can join");
    try app.waitText("Active");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            const st = x.state.workspace.moderation.state() orelse return false;
            return st.join_rule == .restricted;
        }
    }.ready);
    try expectEqualStrings("{\"join_rule\":\"restricted\",\"allow\":[{\"type\":\"m.room_membership\",\"room_id\":\"" ++ space ++ "\"}]}", try lastBody(&app, "state/m.room.join_rules"));

    try app.hub.aliases.put(app.hub.arena.allocator(), "#taken:matrix.test", other);
    try app.click("Edit address");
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
    try app.waitText("Address: #lobby:matrix.test");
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
