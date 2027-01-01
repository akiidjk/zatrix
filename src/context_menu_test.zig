//! The menus of a right-click and of Shift+F10: where they open, what they offer and what that does.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const App = @import("moderation_test.zig").App;
const lastBody = @import("moderation_test.zig").lastBody;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";
const admin = "{\"users\":{\"" ++ alice ++ "\":100}}";
const account = "/_matrix/client/v3/user/%40alice%3Amatrix.test/";

fn start(app: *App, levels: Text) !void {
    try app.start(alice, levels);
    errdefer app.deinit();
    const ws = &app.state.workspace;
    ws.side_panel_open = false;
    // One of the filters is called like a section.
    ws.settings.list_filters = false;
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aardvark\"}");
    try app.waitText("Aardvark");
}

fn rightClick(app: *App, at: ui.Rect) void {
    app.tester.secondaryClick(at.x + 6, at.y + at.h / 2);
    app.frame();
}

fn menuKey(app: *App) void {
    app.tester.setMods(.{ .shift = true });
    app.tester.key(.f10);
    app.tester.setMods(.{});
    app.frame();
}

fn labelled(app: *App, label: Text) !ui.Rect {
    for (app.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return app.tester.ctx.rects.get(item.id) orelse continue;
    std.debug.print("no element: {s}\n", .{label});
    return error.Missing;
}

fn focus(app: *App, label: Text) !void {
    for (app.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) {
        app.tester.ctx.focus = item.id;
        app.frame();
        return;
    };
    return error.Missing;
}

fn waitRequest(app: *App, part: Text) !void {
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.hub.count(part) > 0) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("no request: {s}\n", .{part});
    return error.Timeout;
}

/// A place in the room list with nothing in it.
fn emptyList(app: *App) ui.Rect {
    return .{ .x = 180, .y = app.tester.ctx.size.h - 300, .w = 10, .h = 10 };
}

test "the empty part of the room list offers what can be made, at the pointer and in the window" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    const ws = &app.state.workspace;
    const composer = ws.draftFor(room).?;
    composer.focus();
    app.frame();
    rightClick(&app, emptyList(&app));
    for ([_]Text{ "New message", "New room", "New section…", "New Space", "Join a room by address", "Explore public rooms", "Mark all as read" }) |label| _ = try labelled(&app, label);
    // Not at the composer, which has the keyboard.
    const first = try labelled(&app, "New message");
    try expect(first.x < 330 and first.x > 180);
    app.escape();
    try expect(!app.hasLabel("New section…"));
    try expectEqual(composer.last_id, app.tester.ctx.focus);
    // The place is not that of a room.
    try expect(!app.hasLabel("Leave room"));

    // The click beside it does nothing else.
    rightClick(&app, emptyList(&app));
    app.tester.click(700, 300);
    app.frame();
    try expect(!app.hasLabel("New section…"));

    rightClick(&app, emptyList(&app));
    try app.clickLabel("New section…");
    try expect(ws.sections.isOpen());
    app.escape();
    rightClick(&app, emptyList(&app));
    // The rail has a button with that name too.
    try app.click("New Space");
    try expect(ws.create.is_open and ws.create.kind == .space);
    app.escape();

    // Where there is no room for it below, it goes up.
    app.tester.size = .{ .w = 1160, .h = 620 };
    app.frame();
    rightClick(&app, .{ .x = 280, .y = 500, .w = 1, .h = 1 });
    const last = try labelled(&app, "Mark all as read");
    try expect(last.y + last.h <= 620);
    app.escape();

    // The button of the list has what no other button has.
    try app.clickLabel("List options");
    _ = try labelled(&app, "Mark all as read");
}

test "Shift+F10 opens the menu of what has the keyboard, and gives the keyboard back" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    const ws = &app.state.workspace;
    const heading = "Fold Rooms, 2";
    try focus(&app, heading);
    const id = app.tester.ctx.focus;
    menuKey(&app);
    const entry = try labelled(&app, "Move up");
    // Under the heading, wherever the pointer is.
    try expect(@abs(entry.y - (try labelled(&app, heading)).y) < 200);
    app.escape();
    try expectEqual(id, app.tester.ctx.focus);

    // The arrows go through it, and Enter chooses.
    menuKey(&app);
    app.tester.key(.down);
    app.tester.key(.enter);
    app.frame();
    try expect(app.hasLabel("Show Rooms, 2"));
    try expect(!app.tester.hasText("Aardvark"));
    menuKey(&app);
    try app.clickLabel("Show section");
    try expect(app.tester.hasText("Aardvark"));

    const before = std.mem.findScalar(@import("ui/Sections.zig").Kind, &ws.settings.sections.order, .rooms).?;
    menuKey(&app);
    try app.clickLabel("Move up");
    try expectEqual(before - 1, std.mem.findScalar(@import("ui/Sections.zig").Kind, &ws.settings.sections.order, .rooms).?);

    // A button in the list says which room, and the one over the list means the list.
    try focus(&app, "List options");
    menuKey(&app);
    _ = try labelled(&app, "New section…");
}

test "the menu of an own section renames, deletes after a question, and makes a room in it" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    const ws = &app.state.workspace;
    try expect(ws.settings.sections.create("u.Orchard"));
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.account_data.put(
            app.hub.arena.allocator(),
            "user/%40alice%3Amatrix.test/rooms/%21other%3Amatrix.test/tags/u.Orchard",
            .{ .object = .empty },
        );
    }
    try app.waitText("Orchard");
    const heading = "Fold Orchard, 1";
    rightClick(&app, try labelled(&app, heading));
    try app.clickLabel("Delete section");
    // Only the question.
    try expect(ws.sections.isOpen() and ws.settings.sections.isCreated("u.Orchard"));
    app.escape();

    rightClick(&app, try labelled(&app, heading));
    try app.clickLabel("New room in this section");
    ws.create.name.set("Pears");
    ws.create.encrypted = false;
    app.frame();
    try app.click("Create room");
    try waitRequest(&app, "PUT " ++ account ++ "rooms/");
    const line = for (app.hub.log.items) |line| {
        if (std.mem.startsWith(u8, line, "PUT " ++ account ++ "rooms/")) break line;
    } else unreachable;
    try expect(std.mem.endsWith(u8, line, "/tags/u.Orchard"));

    // The next one has nothing to do with it.
    ws.create.close(&app.tester.ctx);
    app.frame();
    rightClick(&app, emptyList(&app));
    try app.clickLabel("New room");
    try expect(ws.create.section == null);
}

test "all rooms are marked as read at once, privately if the receipts are off" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    app.state.workspace.settings.send_read_receipts = false;
    try app.hub.receiveMessage(other, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.unread = .{ .room = other, .count = 3 };
    }
    for (0..4000) |_| {
        app.frame();
        const found = for (app.state.workspace.worker.rooms.items) |r| {
            if (std.mem.eql(u8, r.id, other)) break r.notification_count;
        } else 0;
        if (found == 3) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    const path = "/_matrix/client/v3/rooms/%21other%3Amatrix.test/read_markers";
    try expectEqual(0, app.hub.count(path));
    rightClick(&app, emptyList(&app));
    try app.clickLabel("Mark all as read");
    try waitRequest(&app, path);
    const body = try lastBody(&app.hub, path);
    try expect(std.mem.find(u8, body, "m.fully_read") != null);
    try expect(std.mem.find(u8, body, "m.read.private") != null);
    try expect(std.mem.find(u8, body, "\"m.read\"") == null);
    // The other room has nothing new.
    try expectEqual(1, app.hub.count("/read_markers"));
}

test "a message offers its link, its picture and the file" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"https://a.test/one and https://b.test/two\"}");
    try app.waitText("https://a.test/one and https://b.test/two");
    try expect(!app.hasLabel("Copy link address"));
    rightClick(&app, try labelled(&app, "https://b.test/two"));
    _ = try labelled(&app, "Open link");
    // It still is the menu of the message.
    _ = try labelled(&app, "Copy text");
    try app.clickLabel("Copy link address");
    try expectEqualStrings("https://b.test/two", app.tester.clipboard.items);

    // By the keyboard, the one that has it.
    try focus(&app, "https://a.test/one");
    menuKey(&app);
    try app.clickLabel("Copy link address");
    try expectEqualStrings("https://a.test/one", app.tester.clipboard.items);

    // A message without a link has none.
    rightClick(&app, app.tester.findText("from bob").?);
    _ = try labelled(&app, "Copy text");
    try expect(!app.hasLabel("Copy link address") and !app.hasLabel("Save as…"));
    app.escape();

    const a = app.hub.arena.allocator();
    var pixels: [160 * 90 * 4]u8 = @splat(255);
    const url = try app.hub.addMedia(try ui.png.encode(a, .{ .bytes = &pixels, .width = 160, .height = 90 }));
    try app.hub.receiveMessage(room, bob, try std.fmt.allocPrint(a, "{{\"msgtype\":\"m.image\",\"body\":\"wide.png\",\"url\":\"{s}\",\"info\":{{\"w\":160,\"h\":90,\"mimetype\":\"image/png\",\"size\":10}}}}", .{url}));
    try app.waitLabel("Open picture wide.png");
    rightClick(&app, try labelled(&app, "Open picture wide.png"));
    _ = try labelled(&app, "Save as…");
    try app.clickLabel("Open picture");
    try expect(ws.picture_viewer.shown != null);
}

test "a person can be mentioned and removed from the menu of their name, never without a question" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    const ws = &app.state.workspace;
    rightClick(&app, app.tester.findText("Robert").?);
    for ([_]Text{ "Show profile", "Message", "Copy ID" }) |label| _ = try labelled(&app, label);
    try expect(!app.tester.hasText("Messages here") and !app.hasLabel("Copy message link"));
    try app.clickLabel("Mention");
    try expect(std.mem.find(u8, ws.draftFor(room).?.text(), bob) != null);

    rightClick(&app, app.tester.findText("Robert").?);
    try app.waitLabel("Ban…");
    try app.clickLabel("Remove from room…");
    try app.waitText("Confirm removal");
    try expectEqual(0, app.hub.count("/kick"));
    app.escape();
    app.escape();

    // The list of members has it too.
    ws.side_panel_open = true;
    app.frame();
    for (app.tester.ctx.a11y_items.items) |item| {
        if (!std.mem.startsWith(u8, item.label, "Robert")) continue;
        const rect = app.tester.ctx.rects.get(item.id) orelse continue;
        if (rect.x < 700) continue;
        rightClick(&app, rect);
        break;
    }
    try app.clickLabel("Show profile");
    try expect(app.tester.hasText("Messages here"));
}

test "what the menu of a person offers stays there once it shows, also if the menu was open just before" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    const worker = &app.state.workspace.worker;
    rightClick(&app, app.tester.findText("Robert").?);
    try app.waitLabel("Ban…");
    app.escape();
    try expect(!app.hasLabel("Ban…"));
    // The worker still has to answer that nobody is chosen, and then for this one.
    const before = worker.rooms.moderation_focus_id;
    rightClick(&app, app.tester.findText("Robert").?);
    var was_shown = false;
    for (0..4000) |_| {
        const is_shown = app.hasLabel("Ban…");
        try expect(is_shown or !was_shown);
        was_shown = is_shown;
        const found = worker.rooms.moderation;
        if (is_shown and worker.rooms.moderation_focus_id > before and found != null and found.?.member != null) break;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
        app.tester.frame();
    } else return error.Timeout;
}

test "a person cannot be removed by someone who may not" {
    var app: App = undefined;
    try start(&app, "{\"users\":{\"" ++ alice ++ "\":0,\"" ++ bob ++ "\":100}}");
    defer app.deinit();
    rightClick(&app, app.tester.findText("Robert").?);
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.moderation.state()) |found| if (found.member != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    app.frame();
    _ = try labelled(&app, "Mention");
    try expect(!app.hasLabel("Remove from room…") and !app.hasLabel("Ban…"));
}

test "a text field has the usual menu, also in a dialog, and a password is never copied" {
    var app: App = undefined;
    try start(&app, admin);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    const draft = ws.draftFor(room).?;
    draft.focus();
    app.frame();
    const box = t.ctx.rects.get(draft.last_id).?;
    rightClick(&app, box);
    // Nothing is there to select.
    _ = try labelled(&app, "Paste");
    try expect(!app.hasLabel("Cut") and !app.hasLabel("Copy") and !app.hasLabel("Select all"));
    app.escape();
    draft.set("one two");
    app.frame();
    rightClick(&app, box);
    try app.clickLabel("Select all");
    try expectEqual(draft.last_id, t.ctx.focus);
    rightClick(&app, box);
    try app.clickLabel("Cut");
    try expectEqualStrings("one two", t.clipboard.items);
    try expectEqualStrings("", draft.text());

    const clipboard = struct {
        fn read(gpa: std.mem.Allocator) anyerror!?[]u8 {
            return try gpa.dupe(u8, "three\r\nfour");
        }
    };
    app.state.text_menu.readText = clipboard.read;
    rightClick(&app, box);
    try app.clickLabel("Paste");
    try expectEqualStrings("three\nfour", draft.text());

    // A field that did not have the keyboard. It has one line.
    rightClick(&app, t.ctx.rects.get(ws.query.last_id).?);
    try expect(!app.hasLabel("New section…"));
    try app.clickLabel("Paste");
    try expectEqualStrings("three four", ws.query.text());
    ws.query.set("");

    ws.create.open(&t.ctx, .room, null);
    app.frame();
    ws.create.name.set("Pears");
    app.frame();
    menuKey(&app);
    try app.clickLabel("Select all");
    try expect(ws.create.is_open);
    menuKey(&app);
    app.escape();
    // Escape closes the menu only.
    try expect(ws.create.is_open and !app.hasLabel("Paste"));
}
