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

test "messages, quotes and find use the names of people, and a name that could deceive has the ID too" {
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
    // One without a name keeps the ID.
    try expect(app.tester.hasText(carol));

    _ = app.tester.shortcut(.{ .key = 'f', .cmd = true });
    app.frame();
    app.tester.typeText("robert");
    app.frame();
    try expect(app.tester.hasText("1 / 2"));
    app.escape();

    try app.hub.setState(room, "m.room.member", carol, carol, "{\"membership\":\"join\",\"displayname\":\"robert \"}");
    try app.waitText("robert (" ++ carol ++ ")");
    try expect(app.tester.hasText("Robert (" ++ bob ++ ")"));
}

test "a name that looks like an ID, or that is empty once cleaned, never stands alone" {
    var app: App = undefined;
    try app.start(null, "");
    defer app.deinit();
    const members = [_]Inbox.RoomMember{
        .{ .user_id = "@a:x", .display_name = "@boss:x" },
        .{ .user_id = "@b:x", .display_name = "\x01Boss" },
        .{ .user_id = "@c:x", .display_name = "  " },
        .{ .user_id = "@d:x", .display_name = "Dora\nsaid yes" },
    };
    for ([_][2]Text{
        .{ "@a:x", "@boss:x (@a:x)" }, .{ "@b:x", "@b:x" },       .{ "@c:x", "@c:x" },
        .{ "@d:x", "Dora" },           .{ "@gone:x", "@gone:x" },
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

fn count(app: *App, text: Text) usize {
    var found: usize = 0;
    for (app.tester.ctx.nodes.items) |node| if (node.content == .text and std.mem.eql(u8, node.content.text.str, text)) {
        found += 1;
    };
    return found;
}
