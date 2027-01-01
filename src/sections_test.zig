//! The sections of the room list, favourite Spaces and people, and marking direct chats by hand,
//! against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const Preferences = @import("Preferences.zig");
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
const other = "!other:matrix.test";
const user_path = "/_matrix/client/v3/user/%40alice%3Amatrix.test/";
const tags_path = user_path ++ "rooms/%21other%3Amatrix.test/tags/";
const element_tag = "element.io.section.";
const element_path = "user/%40alice%3Amatrix.test/account_data/im.vector.web.settings";
const direct_path = "user/%40alice%3Amatrix.test/account_data/m.direct";

fn wait(app: *App, comptime ready: fn (*App) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (ready(app)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

/// Account data as another client sets it.
fn setAccountData(app: *App, path: Text, content: Text) !void {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const a = app.hub.arena.allocator();
    try app.hub.account_data.put(a, path, try std.json.parseFromSliceLeaky(std.json.Value, a, content, .{}));
}

fn synced(app: *App, id: Text) Inbox.Room {
    for (app.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.id, id)) return r;
    return .{ .id = "", .title = "" };
}

/// The room list is left of everything else.
fn listed(app: *App, text: Text) ?ui.Rect {
    const box = app.tester.findText(text) orelse return null;
    return if (box.x < 330) box else null;
}

fn menu(app: *App, text: Text) !void {
    const box = listed(app, text) orelse return error.NoRow;
    app.tester.secondaryClick(box.x + 4, box.y + 4);
    app.frame();
}

fn labelled(app: *App, label: Text) ?ui.Rect {
    for (app.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return app.tester.ctx.rects.get(item.id);
    return null;
}

fn start(app: *App) !void {
    try app.startWith(alice, "{}", "{\"global\":{}}");
    errdefer app.deinit();
    app.state.workspace.side_panel_open = false;
    // One of the filters is called like a section.
    app.state.workspace.settings.list_filters = false;
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Zebra\"}");
    try app.waitText("Aardvark");
    try app.waitText("Zebra");
}

test "a section folds, says what is new in it, and lasts until the next start" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try expect(listed(&app, "Aardvark") != null);
    try app.click("Rooms");
    try expect(listed(&app, "Aardvark") == null);
    // Alt+Down has nowhere to go, and a filter still finds what is folded.
    const before = try std.testing.allocator.dupe(u8, ws.selected.?);
    defer std.testing.allocator.free(before);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.down, .alt = true });
    app.frame();
    try expectEqualStrings(before, ws.selected.?);
    ws.query.set("aard");
    app.frame();
    try expect(listed(&app, "Aardvark") != null);
    ws.query.set("");
    app.frame();

    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.unread = .{ .room = other, .count = 3 };
    }
    try app.waitText("3 new");

    // The choice is one of the settings, which do not say how the section is called.
    try setAccountData(&app, "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/u.secret-plan", "{}");
    try app.waitText("secret-plan");
    try app.click("secret-plan");
    try expect(listed(&app, "Aardvark") == null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const choices: Preferences.Choices = .{ .app = ws.settings.choices() };
    var first: Preferences = .{};
    _ = first.load(io, root);
    _ = first.step(io, root, choices);
    try expectEqual(.saved, first.step(io, root, choices));
    const file = try tmp.dir.readFileAlloc(io, "zatrix/settings.json", std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(file);
    try expect(std.mem.find(u8, file, "secret") == null);
    ws.settings.sections = .{};
    app.frame();
    try expect(listed(&app, "Aardvark") != null);
    var second: Preferences = .{};
    ws.settings.choose(second.load(io, root).app);
    app.frame();
    try expect(listed(&app, "Aardvark") == null);
    try app.click("secret-plan");
    try expect(listed(&app, "Aardvark") != null);
}

test "the settings order the sections, and low priority stays last" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try expect(listed(&app, "Direct messages").?.y < listed(&app, "Rooms").?.y);
    ws.settings.is_open = true;
    ws.settings.tab = .chat;
    app.frame();
    for (0..10) |_| {
        if (labelled(&app, "Move Rooms up")) |button| if (button.y < 900) break;
        app.tester.scroll(580, 700, -200);
        app.frame();
    }
    try app.clickLabel("Move Rooms up");
    try app.clickLabel("Move Rooms up");
    try expect(labelled(&app, "Move Rooms up") == null and labelled(&app, "Move Low priority up") == null);
    ws.settings.is_open = false;
    app.frame();
    try expect(listed(&app, "Rooms").?.y < listed(&app, "Direct messages").?.y);
}

test "low priority goes below everything, and ends being a favourite" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const t = &app.tester;
    try menu(&app, "Aardvark");
    try app.click("Favourited");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, other).favourite;
        }
    }.ready);
    try menu(&app, "Aardvark");
    try app.click("Move to");
    try expect(t.hasText("Now in Favourites"));
    try choose(&app, "Low priority");
    // At once, and then from the server.
    try expect(listed(&app, "Low priority").?.y > listed(&app, "Zebra").?.y and listed(&app, "Aardvark").?.y > listed(&app, "Low priority").?.y);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, other).low_priority and !synced(x, other).favourite and x.state.workspace.echoes.tags.items.len == 0;
        }
    }.ready);
    try expectEqual(1, app.hub.count("PUT " ++ tags_path ++ "m.lowpriority"));
    try expectEqual(1, app.hub.count("DELETE " ++ tags_path ++ "m.favourite"));

    // The server refuses, so it stays where it was.
    app.hub.fault = .{ .match = tags_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    // Not before the list was looked at.
    app.hub.hold_target = tags_path;
    app.hub.hold_request.store(true, .release);
    try menu(&app, "Aardvark");
    // The heading of the list has that name too.
    try app.clickLabel("Low priority");
    // While Low priority is empty, it is hidden; Aardvark moved back under Rooms.
    try expect(listed(&app, "Low priority") == null and listed(&app, "Aardvark").?.y > listed(&app, "Rooms").?.y);
    app.hub.hold_request.store(false, .release);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.echoes.tags.items.len == 0;
        }
    }.ready);
    try expect(listed(&app, "Aardvark").?.y > listed(&app, "Low priority").?.y);
}

/// An entry of the open menu, which is drawn after everything else that has the label.
fn choose(app: *App, label: Text) !void {
    var found: ?ui.Rect = null;
    for (app.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) {
        found = app.tester.ctx.rects.get(item.id);
    };
    const rect = found orelse return error.MissingEntry;
    app.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    app.frame();
}

fn quiet(app: *App) bool {
    return app.state.workspace.echoes.tags.items.len + app.state.workspace.echoes.sections.items.len == 0;
}

test "a room goes into a new section, others can join it, and it stays until it is deleted" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const t = &app.tester;
    try menu(&app, "Aardvark");
    try app.click("Move to");
    try app.click("New section…");
    try expect(app.state.workspace.sections.isOpen());
    // Nothing without a name, and Escape gives up.
    t.key(.enter);
    app.frame();
    try expectEqual(0, app.hub.count("/tags/"));
    app.escape();
    try expect(!app.state.workspace.sections.isOpen());

    try menu(&app, "Aardvark");
    try app.click("Move to");
    try app.click("New section…");
    t.typeText("Work/Ops 1");
    app.frame();
    t.key(.enter);
    app.frame();
    try expect(!app.state.workspace.sections.isOpen());
    try expect(listed(&app, "Work/Ops 1").?.y > listed(&app, "Zebra").?.y);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, other).tags.len == 1;
        }
    }.ready);
    try wait(&app, quiet);
    const section = try elementSection(&app);
    try expectEqualStrings("Work/Ops 1", section.name);
    try expect(std.mem.startsWith(u8, section.tag, element_tag));
    try expectEqualStrings(section.tag, synced(&app, other).tags[0]);

    try menu(&app, "Zebra");
    try app.click("Move to");
    // In the menu, not in the list.
    try app.clickLabel("Work/Ops 1");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, room).tags.len == 1;
        }
    }.ready);
    for ([_]Text{ "Aardvark", "Zebra" }) |name| {
        try menu(&app, name);
        try app.click("Move to");
        try expect(t.hasText("Now in Work/Ops 1"));
        try choose(&app, "Rooms");
    }
    // Empty private sections stay hidden once their last room leaves.
    try expect(listed(&app, "Work/Ops 1") == null);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, room).tags.len + synced(x, other).tags.len == 0;
        }
    }.ready);
    try expectEqual(1, app.hub.count("DELETE " ++ tags_path));
    // Re-add a room via Move to so the section shows again and can be deleted.
    try menu(&app, "Aardvark");
    try app.click("Move to");
    try app.clickLabel("Work/Ops 1");
    try wait(&app, quiet);
    try app.clickLabel("More about Work/Ops 1");
    try choose(&app, "Delete section");
    try expect(t.hasText("Delete section?"));
    try choose(&app, "Delete section");
    try expect(listed(&app, "Work/Ops 1") == null);
}

test "a section is made from the menu of the list, is kept in the account, and is renamed and deleted with its rooms" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.clickLabel("List options");
    try choose(&app, "New section…");
    t.typeText("Plans");
    app.frame();
    t.key(.enter);
    app.frame();
    // Empty private sections stay hidden in the sidebar until a room is put in them.
    try expect(listed(&app, "Plans") == null);
    try expectEqual(0, app.hub.count("/tags/"));

    // It is in the account, not on this device.
    try wait(&app, quiet);
    try expectEqual((@TypeOf(ws.settings.sections){}).created, ws.settings.sections.created);

    try menu(&app, "Aardvark");
    try app.click("Move to");
    try choose(&app, "Plans");
    try wait(&app, quiet);
    try app.clickLabel("More about Plans");
    try choose(&app, "Rename section");
    ws.sections.name.set("Ideas");
    app.frame();
    try choose(&app, "Rename");
    // At once, and then from the server.
    try expect(listed(&app, "Ideas") != null and listed(&app, "Plans") == null);
    try expect(listed(&app, "Aardvark").?.y > listed(&app, "Ideas").?.y);
    try wait(&app, quiet);
    try expectEqual(1, synced(&app, other).tags.len);
    const section = try elementSection(&app);
    try expectEqualStrings("Ideas", section.name);
    try expectEqualStrings(section.tag, synced(&app, other).tags[0]);

    try app.clickLabel("More about Ideas");
    try choose(&app, "Delete section");
    try choose(&app, "Delete section");
    try expect(listed(&app, "Ideas") == null and listed(&app, "Aardvark") != null);
    try wait(&app, quiet);
    try expectEqual(0, synced(&app, other).tags.len);
}

fn middle(rect: ui.Rect) ui.Point {
    return .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
}

/// Presses the row or heading, and moves far enough for a drag.
fn grab(app: *App, text: Text) !void {
    const from = middle(listed(app, text) orelse return error.NoRow);
    app.tester.moveTo(from.x, from.y);
    app.tester.down(from.x, from.y);
    app.tester.settle(0.05);
    app.tester.move(from.x, from.y + 8);
    app.tester.settle(0.05);
    app.tester.settle(0.05);
}

fn carry(app: *App, text: Text) !void {
    const to = middle(listed(app, text) orelse return error.NoTarget);
    app.tester.move(to.x, to.y);
    app.tester.settle(0.05);
}

fn letGo(app: *App) void {
    app.tester.up();
    app.tester.settle(0.05);
    app.frame();
}

/// Whether the section with this heading is marked as the place for what is dragged.
fn isMarked(app: *App, heading: Text) bool {
    const accent = app.tester.ctx.theme.accent;
    const at = listed(app, heading) orelse return false;
    for (app.tester.ctx.nodes.items) |node| {
        const color = node.style.border orelse continue;
        const rect = app.tester.ctx.rects.get(node.id) orelse continue;
        if (std.meta.eql(color, accent) and rect.x < 330 and rect.w > 200 and rect.contains(middle(at))) return true;
    }
    return false;
}

test "a room is dragged to other sections and back, and a heading to another place" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try expect(ws.settings.sections.create("u.Work"));
    app.frame();
    const before = try std.testing.allocator.dupe(u8, ws.selected.?);
    defer std.testing.allocator.free(before);

    try grab(&app, "Aardvark");
    // Every section that could take it is there now, and only the one under the pointer is marked.
    try expect(listed(&app, "Favourites") != null and listed(&app, "Low priority") != null);
    try carry(&app, "Work");
    try expect(isMarked(&app, "Work") and !isMarked(&app, "Favourites"));
    letGo(&app);
    // Not a click, and at once.
    try expectEqualStrings(before, ws.selected.?);
    try expect(listed(&app, "Aardvark").?.y > listed(&app, "Work").?.y);
    try wait(&app, quiet);
    try expectEqualStrings("u.Work", synced(&app, other).tags[0]);

    try grab(&app, "Aardvark");
    try carry(&app, "Favourites");
    letGo(&app);
    try wait(&app, quiet);
    try expect(synced(&app, other).favourite);

    // It is no chat with a person, so that section does not take it. Escape gives up.
    try grab(&app, "Aardvark");
    try carry(&app, "Direct messages");
    try expect(!isMarked(&app, "Direct messages"));
    try carry(&app, "Low priority");
    try expect(isMarked(&app, "Low priority"));
    // No shortcut takes the key, so the drag gets it.
    try expect(!app.tester.shortcut(.{ .key = ui.Shortcut.escape }));
    app.tester.key(.escape);
    letGo(&app);
    try expect(quiet(&app) and synced(&app, other).favourite);

    try grab(&app, "Aardvark");
    try carry(&app, "Rooms");
    letGo(&app);
    try wait(&app, quiet);
    try expect(!synced(&app, other).favourite and synced(&app, other).tags.len == 0);

    // Put Aardvark back in Work so the heading is visible for reordering and language checks.
    try grab(&app, "Aardvark");
    try carry(&app, "Work");
    letGo(&app);
    try wait(&app, quiet);

    // The name that the user gave is not translated, even when the app has such a text.
    app.state.workspace.settings.language = .it;
    app.frame();
    try expect(listed(&app, "Stanze") != null and listed(&app, "Work") != null and listed(&app, "Lavoro") == null);
    app.state.workspace.settings.language = .en;
    app.frame();

    try expect(listed(&app, "Rooms").?.y < listed(&app, "Work").?.y);
    try grab(&app, "Work");
    try carry(&app, "Rooms");
    letGo(&app);
    try expect(listed(&app, "Rooms").?.y > listed(&app, "Work").?.y);
}

test "empty private sections stay hidden until a room is dragged, then take it and hide again when empty" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    const hint = "No rooms yet. Drag one here.";
    try expect(ws.settings.sections.create("u.Work"));
    app.frame();
    // Private sections (Favourites, Low priority, custom Work) stay hidden while empty; Direct messages stays at Home.
    try expect(listed(&app, "No direct messages yet") != null);
    try expect(listed(&app, "Favourites") == null and listed(&app, "Low priority") == null and listed(&app, "Work") == null);

    // Dragging a room reveals them as passing drop targets.
    try grab(&app, "Aardvark");
    try expect(listed(&app, "Favourites") != null and listed(&app, "Low priority") != null and listed(&app, "Work") != null);
    try carry(&app, "Work");
    try expect(isMarked(&app, "Work"));
    letGo(&app);
    try expect(listed(&app, hint) == null and listed(&app, "Aardvark").?.y > listed(&app, "Work").?.y);
    try expect(listed(&app, "Favourites") == null and listed(&app, "Low priority") == null);
    try wait(&app, quiet);

    // This one comes from another device; moving its last room away hides it cleanly.
    try setAccountData(&app, "user/%40alice%3Amatrix.test/rooms/%21room%3Amatrix.test/tags/u.Plans", "{}");
    try app.waitText("Plans");
    try expect(!ws.settings.sections.isCreated("u.Plans"));
    try menu(&app, "Zebra");
    try app.click("Favourited");
    try wait(&app, quiet);
    try expect(listed(&app, "Plans") == null and listed(&app, "Favourites") != null);
}

test "a row has its menu and its notifications at hand under the pointer, also in a compact list" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    const name = if (std.mem.eql(u8, ws.selected.?, other)) "Zebra" else "Aardvark";
    const bell = if (std.mem.eql(u8, ws.selected.?, other)) "Notifications of Zebra" else "Notifications of Aardvark";
    const more = if (std.mem.eql(u8, ws.selected.?, other)) "More about Zebra" else "More about Aardvark";
    var heights: [2]f32 = undefined;
    for ([_]bool{ false, true }, &heights) |compact, *height| {
        ws.settings.compact_sidebar = compact;
        // The button that was clicked last would stay in view.
        t.ctx.focus = 0;
        t.moveTo(700, 5);
        app.frame();
        height.* = listed(&app, "Zebra").?.y - listed(&app, "Aardvark").?.y;
        try expect(labelled(&app, bell) == null and labelled(&app, more) == null);
        const at = middle(listed(&app, name).?);
        t.moveTo(at.x, at.y);
        app.frame();
        try app.clickLabel(bell);
        try expect(t.hasText("Mentions only") and t.hasText("Muted"));
        app.escape();
        app.escape();
        t.moveTo(at.x, at.y);
        app.frame();
        try app.clickLabel(more);
        try expect(t.hasText("Mark as unread") and t.hasText("Leave room"));
        app.escape();
    }
    try expect(@abs(heights[1]) < @abs(heights[0]) - 8);
}

/// The only section in the account data that Element reads.
fn elementSection(app: *App) !struct { tag: Text, name: Text } {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const data = (app.hub.account_data.get(element_path) orelse return error.NoSections).object.get("RoomList.CustomSectionData").?.object;
    try expectEqual(1, data.count());
    return .{ .tag = data.keys()[0], .name = data.values()[0].object.get("name").?.string };
}

test "the sections of Element have its names and order, and changes of either client reach the other" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    const tag_path = "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/" ++ element_tag ++ "one";
    const room_tag_path = "user/%40alice%3Amatrix.test/rooms/%21room%3Amatrix.test/tags/" ++ element_tag ++ "two";
    // The room has the tag before anything says what it is.
    try setAccountData(&app, tag_path, "{\"order\":0}");
    try setAccountData(&app, room_tag_path, "{\"order\":0}");
    try setAccountData(&app, "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/u.later", "{}");
    try app.waitText("later");
    try expect(!app.tester.hasText(element_tag ++ "one"));
    try setAccountData(&app, "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/u.later", "null");
    try setAccountData(&app, element_path,
        \\{"theme":"dark","RoomList.OrderedCustomSections":["m.direct","element.io.section.two","element.io.section.one","chats"],"RoomList.CustomSectionData":{
        \\"element.io.section.one":{"tag":"element.io.section.one","name":"Alpha","spaceId":"home-space"},
        \\"element.io.section.two":{"tag":"element.io.section.two","name":"Zulu"},
        \\"element.io.section.bad":{"tag":"element.io.section.bad","name":7}}}
    );
    try app.waitText("Alpha");
    try expect(listed(&app, "Zulu").?.y < listed(&app, "Alpha").?.y);
    try expect(listed(&app, "Aardvark").?.y > listed(&app, "Alpha").?.y);

    // Moved here, for Element. Alpha becomes empty and hides.
    try menu(&app, "Aardvark");
    try app.click("Move to");
    try choose(&app, "Zulu");
    try expect(listed(&app, "Alpha") == null and listed(&app, "Aardvark").?.y > listed(&app, "Zulu").?.y);
    try wait(&app, quiet);
    try expectEqual(1, app.hub.count("PUT " ++ tags_path ++ element_tag ++ "two"));
    try expectEqual(1, app.hub.count("DELETE " ++ tags_path ++ element_tag ++ "one"));

    // Moved and renamed there.
    try setAccountData(&app, "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/" ++ element_tag ++ "two", "null");
    try setAccountData(&app, tag_path, "{}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            const row = listed(x, "Aardvark") orelse return false;
            return row.y > (listed(x, "Alpha") orelse return false).y;
        }
    }.ready);

    // Renamed and deleted here. What else Element keeps there stays.
    try app.clickLabel("More about Alpha");
    try choose(&app, "Rename section");
    try expectEqualStrings("Alpha", ws.sections.name.text());
    ws.sections.name.set("Beta");
    app.frame();
    try choose(&app, "Rename");
    try expect(listed(&app, "Beta") != null and listed(&app, "Alpha") == null);
    try wait(&app, quiet);
    try expect(listed(&app, "Aardvark").?.y > listed(&app, "Beta").?.y);
    for ([_]Text{ "Beta", "Zulu" }) |name| {
        try app.clickLabel(try std.fmt.allocPrint(app.hub.arena.allocator(), "More about {s}", .{name}));
        try choose(&app, "Delete section");
        try choose(&app, "Delete section");
        try expect(listed(&app, name) == null);
        try wait(&app, quiet);
    }
    try expect(listed(&app, "Aardvark") != null);
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const kept = try std.json.Stringify.valueAlloc(app.hub.arena.allocator(), app.hub.account_data.get(element_path).?, .{});
    try expectEqualStrings(
        \\{"theme":"dark","RoomList.OrderedCustomSections":["m.direct","chats"],"RoomList.CustomSectionData":{"element.io.section.bad":{"tag":"element.io.section.bad","name":7}}}
    , kept);
}

test "a refused section goes away again with its room, and an old one becomes one for Element when it is renamed" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try setAccountData(&app, "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/u.Old", "{}");
    try app.waitText("Old");
    try app.clickLabel("More about Old");
    try choose(&app, "Rename section");
    try choose(&app, "Rename");
    try wait(&app, quiet);
    const section = try elementSection(&app);
    try expectEqualStrings("Old", section.name);
    try expectEqual(1, synced(&app, other).tags.len);
    try expectEqualStrings(section.tag, synced(&app, other).tags[0]);

    // Not an object, so it is left alone.
    try setAccountData(&app, element_path, "[]");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return listed(x, "Old") == null;
        }
    }.ready);
    // Not before the list was looked at.
    app.hub.hold_target = "im.vector.web.settings";
    app.hub.hold_request.store(true, .release);
    defer app.hub.hold_request.store(false, .release);
    try app.clickLabel("List options");
    try choose(&app, "New section…");
    app.tester.typeText("Plans");
    app.frame();
    app.tester.key(.enter);
    app.frame();
    try expect(listed(&app, "Plans") == null);
    try grab(&app, "Aardvark");
    try expect(listed(&app, "Plans") != null);
    app.tester.key(.escape);
    letGo(&app);
    app.hub.hold_request.store(false, .release);
    try wait(&app, quiet);
    try expect(ws.action_notice != null);
    try grab(&app, "Aardvark");
    try expect(listed(&app, "Plans") == null);
    app.tester.key(.escape);
    letGo(&app);
}

test "tags of other clients: only those of the user are sections, in a fixed order" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    for ([_]Text{ "u.beta", "u.Alpha", "old", "org.example.client", "m.server_notice", "u." }) |tag| {
        const path = try std.fmt.allocPrint(app.hub.arena.allocator(), "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/{s}", .{tag});
        try setAccountData(&app, path, "{}");
    }
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, other).tags.len == 3;
        }
    }.ready);
    for ([_]Text{ "u.Alpha", "u.beta", "old" }, synced(&app, other).tags) |wanted, tag| try expectEqualStrings(wanted, tag);
    // It shows once.
    try expect(listed(&app, "Alpha") != null and listed(&app, "beta") == null);
}

fn addSpace(app: *App, id: Text, name: Text) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = id, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(id, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(id, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(id, "m.room.name", "", alice, name);
    for (0..4000) |_| {
        app.frame();
        for (app.state.workspace.worker.rooms.spaces) |s| if (std.mem.eql(u8, s.id, id) and !std.mem.eql(u8, s.title, id)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn spaceMenu(app: *App, label: Text) !void {
    const box = labelled(app, label) orelse return error.NoSpace;
    app.tester.secondaryClick(box.x + 5, box.y + 5);
    app.frame();
}

/// Whether the rail has the Spaces in this order, from the top.
fn expectRail(app: *App, names: []const Text) !void {
    app.frame();
    var y: f32 = 0;
    for (names) |name| {
        const box = labelled(app, name) orelse return error.NoSpace;
        try expect(box.x < 60 and box.y > y);
        y = box.y;
    }
}

test "favourite Spaces are first on the rail and at Home, in the order that the user gives them" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const t = &app.tester;
    try addSpace(&app, "!a:matrix.test", "{\"name\":\"Attic\"}");
    try addSpace(&app, "!b:matrix.test", "{\"name\":\"Barn\"}");
    try addSpace(&app, "!c:matrix.test", "{\"name\":\"Cellar\"}");
    try expectRail(&app, &.{ "Attic", "Barn", "Cellar" });
    try spaceMenu(&app, "Cellar");
    try expect(!t.hasText("Move up") and !t.hasText("Move down"));
    try app.click("Favourited");
    // At once.
    try expectRail(&app, &.{ "Cellar", "Attic", "Barn" });
    try spaceMenu(&app, "Barn");
    try app.click("Favourited");
    try expectRail(&app, &.{ "Barn", "Cellar", "Attic" });
    try spaceMenu(&app, "Barn");
    try expect(!t.hasText("Move up"));
    try app.click("Move down");
    try expectRail(&app, &.{ "Cellar", "Barn", "Attic" });
    try wait(&app, struct {
        fn ready(x: *App) bool {
            const spaces = x.state.workspace.worker.rooms.spaces;
            return x.state.workspace.echoes.tags.items.len == 0 and spaces[0].favourite_order != null and spaces[1].favourite_order != null;
        }
    }.ready);
    try expectRail(&app, &.{ "Cellar", "Barn", "Attic" });
    const tag = "PUT " ++ user_path ++ "rooms/%21c%3Amatrix.test/tags/m.favourite";
    const body = try std.json.parseFromSlice(struct { order: f64 }, std.testing.allocator, try moderation_test.lastBody(&app.hub, tag), .{});
    defer body.deinit();
    try expect(body.value.order > 0 and body.value.order < 0.5);

    app.state.workspace.main_view = .home;
    app.frame();
    // With the favourites and with the Spaces, where the others are below.
    var cards: usize = 0;
    var last: f32 = 0;
    for (t.ctx.a11y_items.items) |item| {
        const box = t.ctx.rects.get(item.id) orelse continue;
        if (box.x < 330) continue;
        if (std.mem.eql(u8, item.label, "Cellar")) {
            cards += 1;
            last = box.x + box.y * 10;
        }
        if (std.mem.eql(u8, item.label, "Attic")) try expect(box.x + box.y * 10 > last);
    }
    try expectEqual(2, cards);
}

test "the card of a person makes the chat with them a favourite" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const t = &app.tester;
    app.state.workspace.moderation.open(&t.ctx, bob);
    app.frame();
    try expect(t.hasText("Message") and !app.hasLabel("Favourite"));
    try setAccountData(&app, direct_path, "{\"" ++ bob ++ "\":[\"" ++ room ++ "\"]}");
    try app.waitLabel("Favourite");
    try app.clickLabel("Favourite");
    try expect(app.hasLabel("Unfavourite") and listed(&app, "Zebra").?.y < listed(&app, "Direct messages").?.y);
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, room).favourite;
        }
    }.ready);
    try app.clickLabel("Unfavourite");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return !synced(x, room).favourite;
        }
    }.ready);
    try expect(app.hasLabel("Favourite"));
}

test "a room is marked as a direct chat by hand, and what other clients listed stays" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const t = &app.tester;
    try setAccountData(&app, direct_path, "{\"@eve:matrix.test\":[\"!old:matrix.test\"],\"org.example\":7}");
    try menu(&app, "Zebra");
    try app.click("Mark as Direct Message");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, room).direct_user != null;
        }
    }.ready);
    const put = "PUT /_matrix/client/v3/" ++ direct_path;
    // The first of the others, as the room has two.
    try expectEqualStrings(carol, synced(&app, room).direct_user.?);
    try expectEqualStrings("{\"@eve:matrix.test\":[\"!old:matrix.test\"],\"org.example\":7,\"" ++ carol ++ "\":[\"" ++ room ++ "\"]}", try moderation_test.lastBody(&app.hub, put));
    try expect(listed(&app, "Zebra").?.y < listed(&app, "Rooms").?.y);

    try menu(&app, "Zebra");
    try expect(!t.hasText("Mark as Direct Message"));
    try app.click("Unmark as Direct Message");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return synced(x, room).direct_user == null;
        }
    }.ready);
    try expectEqualStrings("{\"@eve:matrix.test\":[\"!old:matrix.test\"],\"org.example\":7}", try moderation_test.lastBody(&app.hub, put));
    try expect(listed(&app, "Zebra").?.y > listed(&app, "Rooms").?.y);
}

test "a new section clears a filter and appears as a drop target when dragging" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try addSpace(&app, "!a:matrix.test", "{\"name\":\"Attic\"}");
    try app.clickLabel("Attic");
    try expect(ws.space_id != null);
    ws.room_filter = .unread;
    ws.query.set("nothing has this name");
    app.frame();
    try app.clickLabel("List options");
    try choose(&app, "New section…");
    app.tester.typeText("Plans");
    app.frame();
    app.tester.key(.enter);
    app.frame();
    try expect(ws.room_filter == .all and ws.query.text().len == 0);
    // Empty private section stays hidden until a room is dragged.
    try expect(listed(&app, "Plans") == null);
    try app.clickLabel("Home");
    try grab(&app, "Aardvark");
    try expect(listed(&app, "Plans") != null and app.tester.hasText("No rooms yet. Drag one here."));
    app.tester.key(.escape);
    letGo(&app);
}

test "the rooms stay in place when the connection is ready, so that a click hits the one it was for" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    const after = listed(&app, "Aardvark").?;
    // A sync that ends during the frame makes it ready again.
    for (0..100) |_| {
        ws.worker.ready = false;
        app.frame();
        if (!ws.worker.ready) break;
    } else return error.AlwaysReady;
    try expectEqual(after, listed(&app, "Aardvark").?);
    ws.worker.ready = true;
}
