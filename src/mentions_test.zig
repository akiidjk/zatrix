//! Mentions of people, the room and roles, as they show and as they are sent, against the loopback homeserver.
const std = @import("std");
const relations = @import("relations_test.zig");
const Inbox = @import("Inbox.zig");
const App = relations.App;
const plain = relations.plain;
const bob = relations.bob;
const alice = "@alice:matrix.test";
const expect = std.testing.expect;

fn receive(app: *App, content: []const u8) !void {
    try app.hub.receiveMessage(plain, bob, content);
}

/// alice may notify the room, and bob is the only other Helper.
fn withRoles(app: *App, notify: []const u8) !void {
    const a = app.hub.arena.allocator();
    try app.hub.setState(plain, Inbox.Moderation.role_event, "", bob, "{\"25\":{\"name\":\"Helper\",\"color\":\"#2e9e6b\"}}");
    try app.hub.setState(plain, "m.room.power_levels", "", bob, try std.fmt.allocPrint(a, "{{\"users\":{{\"{s}\":25,\"{s}\":25}},\"notifications\":{{\"room\":{s}}}}}", .{ bob, alice, notify }));
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.system) |sys| if (sys.people.roles.len == 1 and std.mem.eql(u8, sys.people.roles[0].name, "Helper") and sys.people.may_notify == (notify[0] == '0')) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
    return error.NoRoles;
}

test "a mention shows as the name on a pill, also of a bare ID, and opens the card of the person" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.hub.setState(plain, "m.room.member", bob, bob, "{\"membership\":\"join\",\"displayname\":\"Robert\"}");
    try receive(&app, "{\"msgtype\":\"m.text\",\"body\":\"ask " ++ bob ++ " now\"}");
    try app.waitText("ask @Robert now");
    try receive(&app, "{\"msgtype\":\"m.text\",\"body\":\"or Robert\",\"format\":\"org.matrix.custom.html\",\"formatted_body\":\"or <a href=\\\"https://matrix.to/#/" ++ bob ++ "\\\">Robert</a>\"}");
    try app.waitText("or @Robert");
    const pill = app.tool("@Robert, " ++ bob) orelse return error.MissingMention;
    app.tester.click(pill.x + pill.w / 2, pill.y + pill.h / 2);
    app.frame();
    try std.testing.expectEqualStrings(bob, app.state.workspace.moderation.member.?);
}

test "a typed ID notifies the person, and others get a link" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.hub.setState(plain, "m.room.member", bob, bob, "{\"membership\":\"join\",\"displayname\":\"Robert\"}");
    try app.waitText("Robert");
    app.draft(plain).focus();
    app.frame();
    app.tester.typeText("hi " ++ bob ++ " there");
    app.frame();
    // Said over the field, which has one look for all of its text.
    try expect(app.tester.containsText("@Robert"));
    app.tester.key(.enter);
    app.frame();
    const sent = try app.sent(2);
    try App.expectContains(sent, "\"m.mentions\":{\"user_ids\":[\"" ++ bob ++ "\"]}");
    try App.expectContains(sent, "<a href=\\\"https://matrix.to/#/" ++ bob ++ "\\\">" ++ bob ++ "</a>");
}

test "a role notifies its members from the room, a reply and a thread, and an edit does not again" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try withRoles(&app, "0");
    const before = app.hub.events.items.len;
    app.draft(plain).focus();
    app.frame();
    app.tester.typeText("@Help");
    app.frame();
    try expect(app.state.workspace.message_actions.mentions.open);
    app.tester.key(.enter);
    app.frame();
    try std.testing.expectEqualStrings("@Helper ", app.draft(plain).text());
    app.tester.typeText("please");
    app.frame();
    try expect(app.tester.hasText("Notifies 1 person through a role"));
    app.tester.key(.enter);
    app.frame();
    const mentions = "\"m.mentions\":{\"user_ids\":[\"" ++ bob ++ "\"]}";
    const sent = try app.sent(before + 1);
    try App.expectContains(sent, "\"body\":\"@Helper please\"");
    try App.expectContains(sent, mentions);
    try app.synced("@Helper please");

    try app.act("@Helper please", "Edit");
    app.state.workspace.message_actions.edit_buffer.set("@Helper please now");
    app.frame();
    try expect(!app.tester.hasText("Notifies 1 person through a role"));
    try app.click("Save");
    const edited = try app.sent(before + 2);
    // Outside, for those who are new. Inside, for whom the text means.
    const content = (try std.json.parseFromSliceLeaky(std.json.Value, app.hub.arena.allocator(), edited, .{})).object;
    try expect(content.get("m.mentions").?.object.count() == 0);
    try App.expectContains(edited, mentions);
    try app.synced("@Helper please now");

    try app.act("from bob", "Reply");
    app.enter("@helper look");
    try App.expectContains(try app.sent(before + 3), bob);
    try app.act("from bob", "Reply in thread");
    try app.waitText("No replies loaded.");
    app.enter("@Helper here");
    try App.expectContains(try app.sent(before + 4), mentions);
}

test "without the power for it, a role is only text, and the composer says so" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try withRoles(&app, "50");
    const before = app.hub.events.items.len;
    app.draft(plain).focus();
    app.frame();
    app.tester.typeText("@Help");
    app.frame();
    try expect(!app.state.workspace.message_actions.mentions.open);
    app.tester.typeText("er you");
    app.frame();
    try expect(app.tester.hasText("You may not notify roles in this room, so they are only text."));
    app.tester.key(.enter);
    app.frame();
    try expect(std.mem.find(u8, try app.sent(before + 1), bob) == null);
}

test "a message that means the reader keeps its tint under the pointer" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try receive(&app, "{\"msgtype\":\"m.text\",\"body\":\"for you\",\"m.mentions\":{\"user_ids\":[\"" ++ alice ++ "\"]}}");
    try app.waitText("for you");
    try app.tester.hoverText("for you");
    app.frame();
    const mention = app.state.workspace.system.?.tokens.mention;
    for (app.tester.ctx.nodes.items) |node| {
        if (std.meta.eql(node.style.background, @as(?@TypeOf(mention), mention.alpha(0.18)))) break;
    } else return error.NoTint;
}
