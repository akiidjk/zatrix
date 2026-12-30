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

test "a new thread has a name, which the room shows, and its first message goes into it" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const ws = &app.state.workspace;
    app.draft(plain).set("room draft");
    app.frame();
    try app.press("More to send");
    try app.click("Create thread");
    try expect(app.tester.hasText("New thread"));
    ws.threads.name.set("a <new> topic");
    app.draft(plain ++ "\x1fnew").set("the first message");
    app.frame();
    try app.click("Create thread");
    // Other apps show the name as an ordinary message.
    const name = try app.sent(2);
    try App.expectContains(name, "\"body\":\"a <new> topic\"");
    try App.expectContains(name, "a &lt;new&gt; topic</strong>");
    try expect(std.mem.find(u8, name, "m.relates_to") == null);
    const first = try app.sent(3);
    try App.expectContains(first, "\"body\":\"the first message\"");
    try App.expectContains(first, "\"rel_type\":\"m.thread\",\"event_id\":\"$event1\"");
    try app.waitText("started a thread:");
    try std.testing.expectEqualStrings("$event1", ws.active_thread_root.?);
    try std.testing.expectEqualStrings("", app.draft(plain ++ "\x1fnew").text());
    app.enter("the first answer");
    try App.expectContains(try app.sent(4), "\"rel_type\":\"m.thread\",\"event_id\":\"$event1\"");
    try std.testing.expectEqualStrings("room draft", app.draft(plain).text());
}

test "a thread whose first message the server refuses says so, and commands start none" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.press("Threads");
    // How to begin is said where there is none, with a button for it.
    try expect(app.tester.hasText("No threads yet"));
    try app.click("Create thread");
    app.draft(plain ++ "\x1fnew").set("/leave");
    app.frame();
    try app.click("Create thread");
    try expect(app.tester.hasText("Could not create the thread. Try again."));
    try expect(app.state.workspace.active_thread_root == null and app.hub.events.items.len == 1);
    app.hub.fault = .{ .match = "/send/", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    app.state.workspace.threads.create_failed = false;
    app.draft(plain ++ "\x1fnew").set("refused");
    app.frame();
    try app.click("Create thread");
    try app.waitText("Could not create the thread. Try again.");
    // What was typed is still there, and only there, to try again.
    try std.testing.expectEqualStrings("refused", app.draft(plain ++ "\x1fnew").text());
    try app.waitGone("started a thread:");
    app.hub.fault = null;
    try app.click("Create thread");
    try App.expectContains(try app.sent(3), "\"rel_type\":\"m.thread\"");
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
    try app.press("Threads with new replies");
    // The newest answer comes first.
    const newer = lowest(&app, "newer answer");
    const older = lowest(&app, "older answer");
    try expect(newer.x == older.x and newer.y < older.y);

    try app.press("from bob, 1 reply");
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
    try app.waitText("No replies yet");
    try app.click("All threads");
    try answer(&app, "$event0", "answer");
    try app.waitText("1 reply");
    // The panel has buttons with the same names.
    app.state.workspace.side_panel_open = false;
    app.frame();
    try app.hover("from bob");
    try expect(app.tool("Create thread") == null and app.tool("Open thread") != null);
    try app.act("from bob", "Open thread");
    try app.waitText("All threads");
}

test "the threads of the open room are below it in the list of rooms, and a click opens each" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"another topic\"}");
    try app.synced("another topic");
    try expect(app.tool("Thread from bob") == null);
    try answer(&app, "$event0", "first answer");
    try answer(&app, "$event1", "second answer");
    try app.waitText("second answer");
    try app.press("Thread from bob");
    try std.testing.expectEqualStrings("$event0", ws.active_thread_root.?);
    try expect(app.tester.hasText("All threads"));
    // From one to the next, without the way back.
    try app.press("Thread another topic");
    try std.testing.expectEqualStrings("$event1", ws.active_thread_root.?);
    // The next room is where its row is.
    const under = app.tool("Thread another topic").?;
    const next = app.tool("Thread from bob").?;
    try expect(next.y >= under.y + under.h and next.x == under.x);
    try app.open(relations.other);
    try app.waitGone("another topic");
    try expect(app.tool("Thread from bob") == null);
}
