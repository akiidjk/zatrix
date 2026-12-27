//! Slash commands: what each text asks for, and what it does against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const SlashCommands = @import("ui/SlashCommands.zig");
const moderation_test = @import("moderation_test.zig");
const App = moderation_test.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room = "!room:matrix.test";
const rooms_path = "/_matrix/client/v3/rooms/%21room%3Amatrix.test/";

test "a text is a message, a command with its arguments, or refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]Text{ "hello", "/", "/ me", " /me waves", "a /me" }) |text| {
        const message = (try SlashCommands.parse(a, room, text)).message;
        try expectEqualStrings(text, message.body);
        try expectEqual(.text, message.style.msgtype);
    }
    try expectEqualStrings("/foo bar", (try SlashCommands.parse(a, room, "//foo bar")).message.body);
    try expectEqualStrings("/me waves", (try SlashCommands.parse(a, room, "//me waves")).message.body);
    try expectEqualStrings("foo", (try SlashCommands.parse(a, room, "/foo bar")).unknown);

    const me = (try SlashCommands.parse(a, room, "/ME waves  ")).message;
    try expectEqualStrings("waves", me.body);
    try expectEqual(.emote, me.style.msgtype);
    try expectEqualStrings("¯\\_(ツ)_/¯", (try SlashCommands.parse(a, room, "/shrug")).message.body);
    try expectEqualStrings("oh well ¯\\_(ツ)_/¯", (try SlashCommands.parse(a, room, "/shrug oh well")).message.body);
    try expectEqualStrings("(╯°□°)╯︵ ┻━┻", (try SlashCommands.parse(a, room, "/tableflip")).message.body);
    try expectEqualStrings("┬─┬ノ( º _ ºノ)", (try SlashCommands.parse(a, room, "/unflip")).message.body);
    const plain = (try SlashCommands.parse(a, room, "/plain **a** <b>")).message;
    try expectEqualStrings("**a** <b>", plain.body);
    try expect(std.mem.find(u8, plain.style.html.?, "<b>") == null);
    const spoiler = (try SlashCommands.parse(a, room, "/spoiler the \"end\" | <i>they</i> win")).message;
    try expectEqualStrings("[Spoiler: the \"end\"] <i>they</i> win", spoiler.body);
    try expectEqualStrings("<span data-mx-spoiler=\"the &quot;end&quot;\">&lt;i&gt;they&lt;/i&gt; win</span>", spoiler.style.html.?);

    try expectEqualStrings("Ali Ce", (try SlashCommands.parse(a, room, "/nick Ali Ce")).request.set_display_name);
    const topic = (try SlashCommands.parse(a, room, "/topic New things")).request.set_room_topic;
    try expectEqualStrings(room, topic.room_id);
    try expectEqualStrings("New things", topic.topic);
    try expectEqualStrings("#a:matrix.test", (try SlashCommands.parse(a, room, "/join #a:matrix.test")).request.join_room.room);
    try expectEqualStrings(bob, (try SlashCommands.parse(a, room, "/invite " ++ bob)).request.invite_user.user_id);
    try expectEqualStrings(bob, (try SlashCommands.parse(a, room, "/unban " ++ bob)).request.unban_user.user_id);
    const kick = (try SlashCommands.parse(a, room, "/kick " ++ bob)).request.kick_user;
    try expectEqual(null, kick.reason);
    const ban = (try SlashCommands.parse(a, room, "/ban " ++ bob ++ "  too loud ")).request.ban_user;
    try expectEqualStrings(bob, ban.user_id);
    try expectEqualStrings("too loud", ban.reason.?);
    for ([_]Text{ "/leave", "/part" }) |text| try expectEqual(.leave, std.meta.activeTag(try SlashCommands.parse(a, room, text)));
    try expectEqual(.help, std.meta.activeTag(try SlashCommands.parse(a, room, "/help")));

    for ([_]Text{ "/me", "/plain ", "/spoiler", "/nick", "/topic", "/join", "/join nowhere", "/invite bob", "/invite " ++ bob ++ " x", "/kick", "/ban bob", "/unban", "/leave now" }) |text|
        try expectEqual(.usage, std.meta.activeTag(try SlashCommands.parse(a, room, text)));
}

const levels = "{\"users\":{\"" ++ alice ++ "\":100},\"users_default\":0}";

fn start(app: *App) !void {
    try app.start(alice, levels);
    app.state.workspace.side_panel_open = false;
    app.frame();
}

fn draft(app: *App) *ui.TextBuffer {
    return &app.state.workspace.drafts.getPtr(room).?.buffer;
}

fn typed(app: *App, text: Text) void {
    draft(app).focus();
    app.frame();
    app.tester.typeText(text);
    app.frame();
}

fn send(app: *App, text: Text) void {
    typed(app, text);
    app.tester.key(.enter);
    app.frame();
}

fn waitCount(app: *App, part: Text, count: usize) !void {
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.hub.count(part) >= count) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("missing request: {s}\n", .{part});
    return error.RequestTimeout;
}

const send_path = "PUT " ++ rooms_path ++ "send/m.room.message";

test "/me sends an emote that shows with the name, and // sends a slash" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    send(&app, "/me waves");
    try expectEqualStrings("", draft(&app).text());
    try app.waitText("* alice");
    try waitCount(&app, send_path, 1);
    const emote = try moderation_test.lastBody(&app.hub, send_path);
    try expect(std.mem.find(u8, emote, "\"msgtype\":\"m.emote\"") != null);
    try expect(std.mem.find(u8, emote, "\"body\":\"waves\"") != null);

    send(&app, "//foo");
    try waitCount(&app, send_path, 2);
    try expect(std.mem.find(u8, try moderation_test.lastBody(&app.hub, send_path), "\"body\":\"/foo\"") != null);
    try app.waitText("/foo");

    // Shown as typed, not as the emphasis its underscores could mean.
    send(&app, "/shrug");
    try waitCount(&app, send_path, 3);
    try app.waitText("¯\\_(ツ)_/¯");

    // An emote of somebody else goes by their display name.
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.emote\",\"body\":\"nods\"}");
    try app.waitText("* Robert");
}

test "an unknown command is refused with a notice, and the text stays" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    send(&app, "/foo secret");
    try app.waitText("Unknown command /foo. Type /help or start with // to send a slash.");
    try expectEqualStrings("/foo secret", draft(&app).text());
    draft(&app).set("");
    send(&app, "/kick bob");
    try app.waitText("Usage: /kick <@user:server> [reason]");
    try expectEqual(0, app.hub.count(send_path));
    try app.hub.expectNeverReceived("secret");

    draft(&app).set("");
    send(&app, "/help");
    try app.waitText("/spoiler [reason |] <text>");
    try expectEqualStrings("", draft(&app).text());
    app.escape();
    try expect(!app.tester.hasText("/spoiler [reason |] <text>"));
}

test "commands about the room and the profile reach the server, and tell how it went" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const Case = struct { typed: Text, request: Text, body: Text, done: Text };
    for ([_]Case{
        .{ .typed = "/topic New things", .request = "PUT " ++ rooms_path ++ "state/m.room.topic", .body = "\"topic\":\"New things\"", .done = "The topic was changed" },
        .{ .typed = "/nick Ali", .request = "PUT /_matrix/client/v3/profile/", .body = "{\"displayname\":\"Ali\"}", .done = "Your display name was changed" },
        .{ .typed = "/invite @dave:matrix.test", .request = "POST " ++ rooms_path ++ "invite", .body = "\"user_id\":\"@dave:matrix.test\"", .done = "Invitation sent" },
        .{ .typed = "/kick " ++ bob ++ " too loud", .request = "POST " ++ rooms_path ++ "kick", .body = "\"reason\":\"too loud\"", .done = "Removed from the room" },
        .{ .typed = "/ban " ++ bob, .request = "POST " ++ rooms_path ++ "ban", .body = "\"user_id\":\"" ++ bob ++ "\"", .done = "Banned from the room" },
        .{ .typed = "/unban " ++ bob, .request = "POST " ++ rooms_path ++ "unban", .body = "\"user_id\":\"" ++ bob ++ "\"", .done = "The ban was lifted" },
    }) |case| {
        send(&app, case.typed);
        try app.waitText(case.done);
        try expectEqualStrings("", draft(&app).text());
        try expect(std.mem.find(u8, try moderation_test.lastBody(&app.hub, case.request), case.body) != null);
    }
    app.hub.fault = .{ .match = "/state/m.room.topic", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
    send(&app, "/topic Not allowed");
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.commands.count() == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    const failed = for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.startsWith(u8, node.content.text.str, "Could not change the topic: ")) break true;
    } else false;
    try expect(failed);

    send(&app, "/join !new:matrix.test");
    try waitCount(&app, "POST /_matrix/client/v3/join/%21new%3Amatrix.test", 1);
    try expectEqual(0, app.hub.count(send_path));
}

test "/leave asks before it leaves" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    send(&app, "/leave");
    try expect(app.state.workspace.room_menu.id != null);
    try expectEqual(.leave, app.state.workspace.room_menu.page);
    try expectEqual(0, app.hub.count("POST " ++ rooms_path ++ "leave"));
}

test "suggestions follow the name, and keys choose one" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const slash = &app.state.workspace.slash;
    typed(&app, "/");
    try expect(slash.open);
    try expect(app.tester.hasText("/me <text>"));
    typed(&app, "un");
    try expect(app.tester.hasText("/unflip [text]"));
    try expect(app.tester.hasText("/unban <@user:server>"));
    try expect(!app.tester.hasText("/me <text>"));
    app.tester.key(.down);
    app.frame();
    app.tester.key(.enter);
    app.frame();
    try expectEqualStrings("/unban ", draft(&app).text());
    try expect(!slash.open);
    try expectEqual(0, app.hub.count("unban"));

    draft(&app).set("");
    typed(&app, "/top");
    app.tester.key(.tab);
    app.frame();
    try expectEqualStrings("/topic ", draft(&app).text());

    // Escape closes them for this name, and keeps the text and the find of the room.
    draft(&app).set("");
    typed(&app, "/to");
    app.escape();
    try expect(!slash.open);
    try expectEqualStrings("/to", draft(&app).text());
    typed(&app, "p");
    try expect(slash.open);
}

test "a reply does not run a command" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    try app.messageActions();
    try app.click("Reply");
    send(&app, "/topic oops");
    try app.waitText("Commands do not work in a reply. Cancel the reply first.");
    try expectEqualStrings("/topic oops", draft(&app).text());
    try expectEqual(0, app.hub.count(send_path));
    try expectEqual(0, app.hub.count("m.room.topic"));
}
