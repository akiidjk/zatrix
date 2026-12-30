//! Threads as the reader finds and starts them, against the loopback homeserver.
const std = @import("std");
const relations = @import("relations_test.zig");
const App = relations.App;
const plain = relations.plain;
const bob = relations.bob;
const expect = std.testing.expect;

fn answer(app: *App, root: []const u8, body: []const u8) !void {
    const a = app.hub.arena.allocator();
    try app.hub.receiveMessage(plain, bob, try std.fmt.allocPrint(a, "{{\"msgtype\":\"m.text\",\"body\":\"{s}\",\"m.relates_to\":{{\"rel_type\":\"m.thread\",\"event_id\":\"{s}\"}}}}", .{ body, root }));
}

fn press(app: *App, label: []const u8) !void {
    const rect = app.tool(label) orelse return error.MissingButton;
    app.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    app.frame();
}

test "a new thread starts from the menu of the composer with its first message, which becomes its root" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const ws = &app.state.workspace;
    app.draft(plain).set("room draft");
    app.frame();
    try press(&app, "More to send");
    try app.click("Create thread");
    try expect(app.tester.hasText("New thread"));
    app.enter("a new topic");
    // An ordinary message, which others see in the room.
    const first = try app.sent(2);
    try App.expectContains(first, "\"body\":\"a new topic\"");
    try expect(std.mem.find(u8, first, "m.relates_to") == null);
    try app.waitText("No replies loaded.");
    try std.testing.expectEqualStrings("$event1", ws.active_thread_root.?);
    app.enter("the first answer");
    try App.expectContains(try app.sent(3), "\"rel_type\":\"m.thread\",\"event_id\":\"$event1\"");
    try std.testing.expectEqualStrings("room draft", app.draft(plain).text());
}

test "a thread whose first message the server refuses says so, and commands start none" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try press(&app, "Threads");
    // How to begin is said where there is none, with a button for it.
    try expect(app.tester.hasText("No threads yet"));
    try app.click("Create thread");
    app.enter("/leave");
    try expect(app.tester.hasText("Could not create the thread. Try again."));
    try expect(app.state.workspace.active_thread_root == null and app.hub.events.items.len == 1);
    app.hub.fault = .{ .match = "/send/", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    app.state.workspace.threads.create_failed = false;
    app.draft(plain ++ "\x1fnew").set("refused");
    app.frame();
    try app.click("Create thread");
    try app.waitText("Could not create the thread. Try again.");
}

test "the list of threads has the last answer and what is new, and so has the box under the message" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"another topic\"}");
    try app.synced("another topic");
    try expect(app.tool("Threads") != null and app.tool("Threads with new replies") == null);
    try answer(&app, "$event0", "older answer");
    try answer(&app, "$event1", "newer answer");
    // Under the message, without opening anything.
    try app.waitText("newer answer");
    try expect(app.tester.hasText("older answer") and app.shown("1 new") == 2);
    try press(&app, "Threads with new replies");
    // The newest answer comes first.
    const newer = lowest(&app, "newer answer");
    const older = lowest(&app, "older answer");
    try expect(newer.x == older.x and newer.y < older.y);

    try app.click("Open thread");
    try app.waitText("All threads");
    try app.click("All threads");
    // One of both was read.
    try expect(app.tool("Threads with new replies") != null and app.shown("1 new") == 2);
    // Another room does not make the other one read.
    try app.open(relations.other);
    try app.waitGone("another topic");
    try expect(app.tool("Threads with new replies") == null);
    try app.open(plain);
    try app.waitText("another topic");
    try expect(app.tool("Threads with new replies") != null);
}

/// Of the texts in the side panel.
fn lowest(app: *App, text: []const u8) @import("nanoui").ui.Rect {
    var found: @import("nanoui").ui.Rect = .{};
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.eql(u8, node.content.text.str, text) and node.rect.x > found.x) found = node.rect;
    }
    return found;
}

test "the actions of a message open its thread if there is one, and else create it" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.useTool("from bob", "Create thread");
    try app.waitText("No replies loaded.");
    try app.click("All threads");
    try answer(&app, "$event0", "answer");
    try app.waitText("1 reply");
    // The panel has buttons with the same names.
    app.state.workspace.side_panel_open = false;
    app.frame();
    try app.tester.hoverText("from bob");
    app.frame();
    try expect(app.tool("Create thread") == null and app.tool("Open thread") != null);
    try app.act("from bob", "Open thread");
    try app.waitText("All threads");
}
