//! Rooms that the user marks as unread, upgrades of rooms, and the way between an old room and the one
//! that replaced it, against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const moderation_test = @import("moderation_test.zig");
const App = moderation_test.App;
const Party = moderation_test.Party;
const lastBody = moderation_test.lastBody;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";
const next = "!next:matrix.test";
const admin = "{\"users\":{\"" ++ alice ++ "\":100}}";
const rooms_path = "/_matrix/client/v3/rooms/%21room%3Amatrix.test/";
const other_data = "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/account_data/";
const room_data = "user/%40alice%3Amatrix.test/rooms/%21room%3Amatrix.test/account_data/";
const put = "PUT /_matrix/client/v3/";
const marked = ", " ++ design.marked_label;

fn wait(app: *App, context: anytype, comptime ready: fn (*App, @TypeOf(context)) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (ready(app, context)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn setAccountData(app: *App, path: Text, content: Text) !void {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const a = app.hub.arena.allocator();
    try app.hub.account_data.put(a, path, try std.json.parseFromSliceLeaky(std.json.Value, a, content, .{}));
}

fn synced(app: *App, id: Text) ?Inbox.Room {
    for (app.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.id, id)) return r;
    return null;
}

/// Waits until the synced mark is this, with nothing on its way.
fn waitMarked(app: *App, id: Text, unread: bool) !void {
    try wait(app, .{ id, unread }, struct {
        fn ready(x: *App, want: struct { Text, bool }) bool {
            const found = synced(x, want[0]) orelse return false;
            return found.marked_unread == want[1] and x.state.workspace.echoes.marks.items.len == 0;
        }
    }.ready);
}

fn waitSelected(app: *App, id: Text) !void {
    try wait(app, id, struct {
        fn ready(x: *App, want: Text) bool {
            return std.mem.eql(u8, x.state.workspace.selected orelse "", want);
        }
    }.ready);
}

/// The button that a screen reader finds for a room, in the list or beside it.
fn row(app: *App, title: Text, in_list: bool) ?ui.access.Element {
    var elements: std.ArrayList(ui.access.Element) = .empty;
    ui.access.tree(&app.tester.ctx, app.tester.ctx.alloc(), &elements) catch return null;
    for (elements.items) |element| {
        // The bar of recent rooms is above the list.
        if (std.mem.startsWith(u8, element.label, "Go to ")) continue;
        if (element.role == .button and std.mem.find(u8, element.label, title) != null and (element.rect.x < 330) == in_list) return element;
    }
    return null;
}

fn isMarked(app: *App, title: Text, in_list: bool) bool {
    return std.mem.find(u8, (row(app, title, in_list) orelse return false).label, marked) != null;
}

fn menu(app: *App, title: Text) !void {
    const rect = (row(app, title, true) orelse return error.NoRow).rect;
    app.tester.secondaryClick(rect.x + 5, rect.y + 5);
    app.frame();
}

fn openRow(app: *App, title: Text) !void {
    const rect = (row(app, title, true) orelse return error.NoRow).rect;
    app.tester.click(rect.x + 5, rect.y + 5);
    app.frame();
}

/// The version is at the end of a page that scrolls.
fn clickBelow(app: *App, label: Text) !void {
    const size = app.tester.ctx.size;
    app.tester.scroll(size.w / 2, size.h / 2, -2000);
    app.frame();
    try app.click(label);
}

fn start(app: *App) !void {
    try app.start(alice, admin);
    errdefer app.deinit();
    app.state.workspace.side_panel_open = false;
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Zebra\"}");
    try app.waitText("Aardvark");
    try app.waitText("Zebra");
}

test "a room is marked as unread from its menu, shows it everywhere, and is read once it is opened" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    const path = put ++ other_data ++ "m.marked_unread";
    try menu(&app, "Aardvark");
    try app.click("Mark as unread");
    // At once.
    try expect(isMarked(&app, "Aardvark", true) and !isMarked(&app, "Zebra", true));
    try waitMarked(&app, other, true);
    try expectEqualStrings("{\"unread\":true}", try lastBody(&app.hub, path));
    try expect(isMarked(&app, "Aardvark", true) and synced(&app, other).?.notification_count == 0);

    ws.main_view = .notifications;
    app.frame();
    try expect(isMarked(&app, "Aardvark", false) and row(&app, "Zebra", false) == null and !app.tester.hasText("You're all caught up"));
    ws.main_view = .home;
    app.frame();
    try expect(isMarked(&app, "Aardvark", false) and !app.tester.hasText("You're all caught up"));
    ws.main_view = .timeline;
    app.frame();
    // In a folded section too, and the next unread room is this one.
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.down, .alt = true, .shift = true });
    app.frame();
    try waitSelected(&app, other);
    try expect(!isMarked(&app, "Aardvark", true));
    try waitMarked(&app, other, false);
    try expectEqualStrings("{\"unread\":false}", try lastBody(&app.hub, path));
    try expectEqual(2, app.hub.count(path));

    try menu(&app, "Zebra");
    try app.click("Mark as unread");
    try waitMarked(&app, room, true);
    try menu(&app, "Zebra");
    try app.click("Mark as read");
    try waitMarked(&app, room, false);
}

test "a mark that the server refuses goes away again" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    app.hub.fault = .{ .match = "m.marked_unread", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try menu(&app, "Aardvark");
    {
        // The server does not answer before the mark was seen.
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.click("Mark as unread");
        try expect(isMarked(&app, "Aardvark", true));
    }
    try waitMarked(&app, other, false);
    try expect(!isMarked(&app, "Aardvark", true));
    try app.waitText("Action failed: not allowed");
}

test "the open room stays marked until the user comes back, or writes in it" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try menu(&app, "Zebra");
    try app.click("Mark as unread");
    try waitMarked(&app, room, true);
    // Neither time nor a click on what is open already ends it.
    for (0..20) |_| app.frame();
    try openRow(&app, "Zebra");
    try expect(isMarked(&app, "Zebra", true));
    try openRow(&app, "Aardvark");
    try waitSelected(&app, other);
    try expect(isMarked(&app, "Zebra", true));
    try openRow(&app, "Zebra");
    try waitSelected(&app, room);
    try expect(!isMarked(&app, "Zebra", true));
    try waitMarked(&app, room, false);

    try menu(&app, "Zebra");
    try app.click("Mark as unread");
    try waitMarked(&app, room, true);
    ws.draftFor(room).?.set("Hello");
    app.frame();
    try app.click("Send");
    try expect(!isMarked(&app, "Zebra", true));
    try waitMarked(&app, room, false);

    // Another page is away too, also with the same room behind it.
    try menu(&app, "Zebra");
    try app.click("Mark as unread");
    try waitMarked(&app, room, true);
    ws.main_view = .home;
    app.frame();
    try expect(isMarked(&app, "Zebra", true));
    try openRow(&app, "Zebra");
    try waitMarked(&app, room, false);
}

test "a mark of another client counts, and its older type only without the new one" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    try setAccountData(&app, other_data ++ "com.famedly.marked_unread", "{\"unread\":true}");
    try waitMarked(&app, other, true);
    try setAccountData(&app, other_data ++ "m.marked_unread", "{\"unread\":false}");
    try waitMarked(&app, other, false);
    try setAccountData(&app, room_data ++ "m.marked_unread", "{\"unread\":\"yes\"}");
    try setAccountData(&app, other_data ++ "m.marked_unread", "{\"unread\":true}");
    try waitMarked(&app, other, true);
    try expect(!synced(&app, room).?.marked_unread);
    // The user did not open it, so it stays.
    try expectEqual(0, app.hub.count(put ++ other_data));
}

test "an upgrade asks first, takes a version, and leads to the new room and back" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    const path = "POST " ++ rooms_path ++ "upgrade";
    try app.hub.setState(room, "m.room.create", "", alice, "{\"room_version\":\"10\",\"creator\":\"" ++ alice ++ "\"}");
    ws.manage(room, .advanced);
    try app.waitText("Room version 10");
    try clickBelow(&app, "Upgrade room…");
    try expect(app.tester.hasText("Upgrading archives this room and creates a replacement room with the new version."));
    try expectEqualStrings("11", ws.moderation.version.text());
    try clickBelow(&app, "Cancel");
    try clickBelow(&app, "Upgrade room…");
    for ([_]Text{ "", "1 1", "11\"" }) |wrong| {
        ws.moderation.version.set(wrong);
        app.frame();
        try clickBelow(&app, "Confirm upgrade");
    }
    try expectEqual(0, app.hub.count(path));

    app.hub.fault = .{ .match = "/upgrade", .status = "400 Bad Request", .body = "{\"errcode\":\"M_UNSUPPORTED_ROOM_VERSION\",\"error\":\"synthetic\"}" };
    ws.moderation.version.set("99");
    app.frame();
    try clickBelow(&app, "Confirm upgrade");
    try app.waitText("The server cannot make a room of this version.");
    try clickBelow(&app, "Dismiss");
    try clickBelow(&app, "Upgrade room…");
    ws.moderation.version.set("12");
    app.frame();
    try clickBelow(&app, "Confirm upgrade");
    const made = "!upgraded2:matrix.test";
    try waitSelected(&app, made);
    try expectEqualStrings("{\"new_version\":\"12\"}", try lastBody(&app.hub, path));
    try expect(ws.managed_id == null and ws.main_view == .timeline);

    // Both ways.
    try app.waitText("View older messages");
    try app.click("View older messages");
    try waitSelected(&app, room);
    try app.waitText("Open new room");
    try app.click("Open new room");
    try waitSelected(&app, made);
    try expectEqual(0, app.hub.count("/join/"));

    ws.manage(room, .advanced);
    try app.waitText("This room has been replaced by a newer one.");
    try expect(!app.tester.hasText("Upgrade room…"));
}

test "an upgrade whose answer got lost is not done twice" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, admin);
    try party.synced(alice);
    const request: Inbox.Action.Request = .{ .upgrade_room = .{ .room_id = room, .version = "12" } };
    party.hub.fault = .{ .match = "/upgrade", .status = "502 Bad Gateway", .after = true };
    try party.expect(request, .server);
    var action = try party.finish(party.worker.submit(request).?);
    defer action.deinit();
    try expectEqualStrings("!upgraded2:matrix.test", action.outcome.?.room_id);
    try expectEqual(1, party.hub.count("/upgrade"));
}

test "a replaced room takes no messages, says why, and leads to a room that must be joined" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try expect(t.hasText("Send"));
    try app.hub.setState(room, "m.room.tombstone", "", bob, "{\"body\":\"We moved to a bigger place\",\"replacement_room\":\"" ++ next ++ "\"}");
    try app.waitText("We moved to a bigger place");
    try expect(t.hasText("This room has been replaced and takes no new messages.") and !t.hasText("Send"));
    // Typing and dropped files go nowhere either, and no message can be answered.
    t.typeText("lost");
    t.drop(700, 700, &.{"file:///synthetic"}, "");
    app.frame();
    try expectEqualStrings("", ws.draftFor(room).?.text());
    try expect(ws.staged_attachment == null and ws.staged_notice == null);
    try app.messageActions();
    try expect(!t.hasText("Reply"));
    app.escape();

    for (0..design.presets.len) |preset| for ([_][2]f32{ .{ 1440, 900 }, .{ 1040, 720 }, .{ 700, 700 }, .{ 375, 600 } }) |size| {
        app.state.gallery.preset = preset;
        t.resize(size[0], size[1]);
        ws.show_room = true;
        app.frame();
        for ([_]Text{ "We moved to a bigger place", "Open new room" }) |label| {
            const rect = t.findText(label) orelse return error.Missing;
            try expect(rect.x >= 0 and rect.x + rect.w <= size[0] and rect.y + rect.h <= size[1]);
        }
    };
    t.resize(1160, 1400);
    app.frame();

    // Nobody lets the user in yet.
    try app.click("Open new room");
    try app.waitText("Action failed: not found");
    try waitSelected(&app, room);
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.invites.append(app.hub.arena.allocator(), .{ .room = next, .sender = bob, .user = alice });
    }
    try app.click("Open new room");
    try waitSelected(&app, next);
    // Through the server of whoever replaced it.
    try expectEqual(2, app.hub.count("/join/%21next%3Amatrix.test?via=matrix.test"));
    try expect(t.hasText("Send"));
}

test "a tombstone without a room has no button, and an empty one is none" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    try app.hub.setState(room, "m.room.tombstone", "", bob, "{\"body\":\"Closed\",\"replacement_room\":\"elsewhere\"}");
    try app.waitText("Closed");
    try expect(!app.tester.hasText("Open new room") and !app.tester.hasText("Send"));
    try app.hub.setState(room, "m.room.tombstone", "", bob, "{}");
    try app.waitText("Send");
    try expect(!app.tester.hasText("Closed"));
}
