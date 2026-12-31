//! What the open conversation shows around the messages: who wrote, when, about what, and what is meant
//! for the user. Against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const App = @import("moderation_test.zig").App;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const room = "!room:matrix.test";
const day_ms = 86_400_000;

fn now() i64 {
    return std.Io.Clock.real.now(std.testing.io).toMilliseconds();
}

test "messages, quotes and find use the names of people, and a name that two share says whose it is" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    // It has the IDs and the topic too.
    app.state.workspace.side_panel_open = false;
    const text = "m.room.message";
    try app.hub.receiveAt(now(), room, bob, text, "{\"msgtype\":\"m.text\",\"body\":\"shall we\"}");
    try app.hub.receiveAt(now(), room, carol, text, "{\"msgtype\":\"m.text\",\"body\":\"we shall\",\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$event1\"}}}");
    try app.waitText("we shall");
    try expect(!app.tester.hasText(bob));
    // Over the message from before and the first one of these, and in the quote.
    try std.testing.expectEqual(3, count(&app, "Robert"));
    // One without a name goes by the localpart.
    try expect(app.tester.hasText("carol") and !app.tester.hasText(carol));

    _ = app.tester.shortcut(.{ .key = 'f', .cmd = true });
    app.frame();
    app.tester.typeText("robert");
    app.frame();
    try expect(app.tester.hasText("1 / 2"));
    app.escape();

    try app.hub.setState(room, "m.room.member", carol, carol, "{\"membership\":\"join\",\"displayname\":\"robert \"}");
    try app.waitText("robert (carol)");
    try expect(app.tester.hasText("Robert (bob)"));
}

test "a name that looks like an ID, or that is empty once cleaned, is none, and the ID shows only if nothing else tells two apart" {
    var app: App = undefined;
    try app.start(null, "");
    defer app.deinit();
    const members = [_]Inbox.RoomMember{
        .{ .user_id = "@a:x", .display_name = "@boss:x" },
        .{ .user_id = "@b:x", .display_name = "\x01Boss" },
        .{ .user_id = "@c:x", .display_name = "  " },
        .{ .user_id = "@d:x", .display_name = "Dora\nsaid yes" },
        .{ .user_id = "@eve:x", .display_name = "Eve" },
        .{ .user_id = "@eve:y" },
        // Passes for the one without a name.
        .{ .user_id = "@mallory:x", .display_name = "C" },
    };
    for ([_][2]Text{
        .{ "@a:x", "a" },              .{ "@b:x", "b" },              .{ "@c:x", "c (c)" },
        .{ "@d:x", "Dora" },           .{ "@gone:x", "gone" },        .{ "@mallory:x", "C (mallory)" },
        .{ "@eve:x", "Eve (@eve:x)" }, .{ "@eve:y", "eve (@eve:y)" },
    }) |case| try expectEqualStrings(case[1], design.personName(&app.tester.ctx, &members, case[0]));
}

test "days have names, and the topic and a mention of the user show" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    // It has the IDs and the topic too.
    app.state.workspace.side_panel_open = false;
    const text = "m.room.message";
    try app.hub.setState(room, "m.room.topic", "", alice, "{\"topic\":\"Ship it\\nand more\"}");
    try app.hub.receiveAt(1_700_000_000_000, room, bob, text, "{\"msgtype\":\"m.text\",\"body\":\"long ago\"}");
    try app.hub.receiveAt(now() - day_ms, room, bob, text, "{\"msgtype\":\"m.text\",\"body\":\"the day before\"}");
    try app.hub.receiveAt(now(), room, bob, text, "{\"msgtype\":\"m.text\",\"body\":\"for someone else\",\"m.mentions\":{\"user_ids\":[\"" ++ carol ++ "\"]}}");
    try app.hub.receiveAt(now(), room, alice, text, "{\"msgtype\":\"m.text\",\"body\":\"from me\",\"m.mentions\":{\"user_ids\":[\"" ++ alice ++ "\"]}}");
    try app.waitText("from me");
    app.state.workspace.customization.chat.clock.zone = .utc;
    app.frame();
    try expect(app.tester.hasText("14 November 2023 UTC"));
    try expect(app.tester.hasText("Yesterday") and app.tester.hasText("Today"));
    // Its first line only.
    try expect(app.tester.hasText("Ship it"));

    try expect(!app.hasLabel("Mentions you"));
    try app.hub.receiveAt(now(), room, bob, text, "{\"msgtype\":\"m.text\",\"body\":\"for you\",\"m.mentions\":{\"user_ids\":[\"" ++ alice ++ "\"]}}");
    try app.waitText("for you");
    try expect(app.hasLabel("Mentions you"));

    app.state.workspace.settings.language = .it;
    app.frame();
    try expect(app.tester.hasText("14 novembre 2023 UTC") and app.tester.hasText("Ieri"));
}

test "a narrow window shows a thread and the details as a page, which leaves nothing behind it to reach or to read" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.side_panel_open = false;
    try app.hub.receiveAt(now(), room, carol, "m.room.message", "{\"msgtype\":\"m.text\",\"body\":\"in the thread\",\"m.relates_to\":{\"rel_type\":\"m.thread\",\"event_id\":\"$event0\"}}");
    try app.waitText("1 reply");
    t.resize(700, 600);
    ws.show_room = true;
    app.frame();
    try app.click("1 reply");
    try expect(t.hasText("in the thread") and t.hasText("All threads"));
    // Its composer is there, and the one of the room is not.
    for (0..40) |_| {
        t.key(.tab);
        app.frame();
        try expect(t.ctx.focus != ws.draftFor(room).?.last_id);
    }
    try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    const read = app.hub.count("/read_markers");
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"behind the page\"}");
    try app.waitText("behind the page");
    for (0..150) |_| {
        app.frame();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(read, app.hub.count("/read_markers"));
    app.escape();
    try expect(!ws.side_page and !t.hasText("All threads") and t.hasText("behind the page"));

    try app.clickLabel("Side panel");
    try expect(t.hasText("Room shortcuts"));
    try app.clickLabel("Back");
    try expect(!t.hasText("Room shortcuts"));
    try app.clickLabel("More about this room");
    try app.click("Pinned messages");
    try expect(t.hasText("No pinned messages in this room."));
    // It is the panel once there is room for both, and no page when that is gone again.
    t.resize(1240, 700);
    app.frame();
    try expect(ws.side_panel_open and t.hasText("No pinned messages in this room.") and t.hasText("behind the page"));
    t.resize(700, 600);
    app.frame();
    try expect(!t.hasText("No pinned messages in this room."));
}

test "a side panel never squeezes the conversation, and a picture fits its column" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try app.hub.receiveAt(now(), room, bob, "m.room.message", "{\"msgtype\":\"m.image\",\"body\":\"wide.png\",\"url\":\"mxc://matrix.test/none\",\"info\":{\"w\":1600,\"h\":900,\"mimetype\":\"image/png\",\"size\":10}}");
    try app.waitText("wide.png · 10 B");
    for ([_]f32{ 780, 800, 960, 1040, 1100, 1240 }) |width| for ([_]bool{ false, true }) |is_open| {
        t.resize(width, 720);
        ws.side_panel_open = is_open;
        ws.side_panel_tab = .details;
        app.frame();
        app.frame();
        const chat = t.ctx.rects.get(ws.chat_id).?;
        try expect(chat.w >= design.space.conversation_min);
        for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, "Save as…") or std.mem.eql(u8, item.label, "Send")) {
            const rect = t.ctx.rects.get(item.id) orelse continue;
            // Without the padding of the timeline.
            if (rect.x < chat.x + chat.w) try expect(rect.x + rect.w <= chat.x + chat.w - 14);
        };
    };
}

test "a message that was refused says so under its text, and goes away with Dismiss" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    app.hub.fault = .{ .match = "/send/m.room.message/", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    const draft = ws.draftFor(room).?;
    draft.set("refused");
    draft.focus();
    app.frame();
    app.tester.key(.enter);
    try app.waitText("Failed to send");
    const body = app.tester.findText("refused").?;
    const status = app.tester.findText("Failed to send").?;
    try expect(status.y >= body.y + body.h and status.y < body.y + 60);
    try app.click("Dismiss");
    for (0..200) |_| {
        app.frame();
        if (!app.tester.hasText("refused")) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    } else return error.StillThere;
}

test "a file is named once, and a caption stays" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    app.state.workspace.side_panel_open = false;
    try app.hub.receiveAt(now(), room, bob, "m.room.message", "{\"msgtype\":\"m.file\",\"body\":\"plan.pdf\",\"url\":\"mxc://matrix.test/plan\",\"info\":{\"mimetype\":\"application/pdf\",\"size\":2048}}");
    try app.hub.receiveAt(now(), room, bob, "m.room.message", "{\"msgtype\":\"m.file\",\"body\":\"please read\",\"filename\":\"notes.bin\",\"url\":\"mxc://matrix.test/notes\",\"info\":{\"mimetype\":\"application/octet-stream\",\"size\":2048}}");
    try app.waitText("please read");
    try std.testing.expectEqual(1, count(&app, "plan.pdf"));
    try std.testing.expectEqual(1, count(&app, "notes.bin"));
    try expect(t.hasText("PDF · 2 KB") and t.hasText("File · 2 KB"));
}

test "lines stay short in a wide window, and the composer is as wide as the messages" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try app.hub.receiveAt(now(), room, bob, "m.room.message", "{\"msgtype\":\"m.text\",\"body\":\"many words " ++ @as([600]u8, @splat('x')) ++ "\"}");
    try app.hub.receiveAt(now(), room, bob, "m.room.message", "{\"msgtype\":\"m.text\",\"body\":\"after it\"}");
    try app.waitText("after it");
    for ([_]f32{ 1040, 1440, 2560 }) |width| for ([_]bool{ false, true }) |is_open| {
        ws.side_panel_open = is_open;
        t.resize(width, 720);
        t.settle(0);
        const chat = t.ctx.rects.get(ws.chat_id).?;
        const words = for (t.ctx.nodes.items) |node| {
            if (node.content == .text and std.mem.startsWith(u8, node.content.text.str, "many words")) break node.rect;
        } else return error.Missing;
        const send = for (t.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, "Send")) break t.ctx.rects.get(item.id).?;
        } else return error.Missing;
        try expect(words.w <= design.space.reading_max);
        // As far from the one side as from the other.
        const right = chat.x + chat.w - words.x - words.w;
        try std.testing.expectApproxEqAbs(@max(20, (chat.w - design.space.reading_max) / 2), right, 1.5);
        try expect(send.x + send.w <= words.x + words.w + 2 and send.x + send.w > words.x + words.w - 12);
    };
}

fn count(app: *App, text: Text) usize {
    var found: usize = 0;
    for (app.tester.ctx.nodes.items) |node| if (node.content == .text and std.mem.eql(u8, node.content.text.str, text)) {
        found += 1;
    };
    return found;
}

test "the messages stay where they are while a text begins and while the way to the latest shows" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    for (0..30) |i| try app.hub.receiveAt(now(), room, bob, "m.room.message", t.ctx.print("{{\"msgtype\":\"m.text\",\"body\":\"line {d}\"}}", .{i}));
    try app.waitText("line 29");
    ws.show_room = true;
    const rs = ws.room_states.getPtr(room).?;
    for ([_]f32{ 1040, 375 }) |width| {
        t.resize(width, 720);
        t.settle(0.2);
        rs.list.scrollToEnd(&t.ctx);
        t.settle(0.2);
        const whole = t.ctx.rects.get(rs.scroll_id).?;
        ws.draftFor(room).?.set("a");
        t.ctx.changed = true;
        t.settle(0.2);
        try std.testing.expectEqual(whole, t.ctx.rects.get(rs.scroll_id).?);
        ws.draftFor(room).?.set("");
        t.scroll(whole.x + whole.w / 2, whole.y + 100, 400);
        t.settle(0.2);
        try expect(t.hasText("Jump to latest"));
        try std.testing.expectEqual(whole, t.ctx.rects.get(rs.scroll_id).?);
        try app.click("Jump to latest");
        t.settle(0.5);
        try expect(!t.hasText("Jump to latest"));
    }
}
