//! Headless user flows of polls against the loopback homeserver, in plain and, with `-Dcrypto`, in
//! encrypted rooms.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const encryption = @import("encryption_test.zig");
const relations = @import("relations_test.zig");
const App = relations.App;
const contains = App.expectContains;
const plain = relations.plain;
const bob = relations.bob;
const alice = "@alice:matrix.test";
const carol = "@carol:matrix.test";
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const hidden = "Results hidden until poll ends";

/// What a screen reader finds under the label.
pub fn find(t: *ui.Tester, label: Text) ?ui.access.Element {
    var elements: std.ArrayList(ui.access.Element) = .empty;
    ui.access.tree(&t.ctx, t.ctx.alloc(), &elements) catch return null;
    for (elements.items) |element| if (std.mem.eql(u8, element.label, label)) return element;
    return null;
}

pub fn press(t: *ui.Tester, label: Text) !void {
    const rect = (find(t, label) orelse {
        std.debug.print("missing: {s}\n", .{label});
        return error.MissingButton;
    }).rect;
    t.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    t.ctx.changed = true;
    t.settle(0.1);
}

pub fn waitFor(t: *ui.Tester, label: Text) !void {
    for (0..4000) |_| {
        t.settle(0.05);
        if (find(t, label) != null) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("missing: {s}\n", .{label});
    return error.TextTimeout;
}

pub fn ignore(hub: *TestHomeserver, user: Text) !void {
    hub.mutex.lockUncancelable(io);
    defer hub.mutex.unlock(io);
    const a = hub.arena.allocator();
    const list = try std.fmt.allocPrint(a, "{{\"ignored_users\":{{\"{s}\":{{}}}}}}", .{user});
    try hub.account_data.put(a, "user/%40alice%3Amatrix.test/account_data/m.ignored_user_list", try std.json.parseFromSliceLeaky(std.json.Value, a, list, .{}));
}

fn fill(ws: anytype, question: Text, answers: []const Text) void {
    ws.polls.question.set(question);
    for (answers, 0..) |answer, index| ws.polls.answers[index].set(answer);
    ws.polls.count = @max(2, answers.len);
}

fn pollStart(comptime kind: Text) Text {
    return "{\"m.text\":[{\"body\":\"Drink?\"}],\"m.poll\":{\"kind\":\"" ++ kind ++ "\",\"max_selections\":1,\"question\":{\"m.text\":[{\"body\":\"Drink?\"}]}," ++
        "\"answers\":[{\"m.id\":\"t\",\"m.text\":[{\"body\":\"Tea\"}]},{\"m.id\":\"m\",\"m.text\":[{\"body\":\"Milk\"}]}]}}";
}

fn vote(app: *App, ts: i64, user: Text, answers: Text) !void {
    var buffer: [256]u8 = undefined;
    try app.hub.receiveAt(ts, plain, user, "m.poll.response", try std.fmt.bufPrint(&buffer, "{{\"m.relates_to\":{{\"rel_type\":\"m.reference\",\"event_id\":\"$event1\"}},\"m.selections\":{s}}}", .{answers}));
}

fn end(app: *App, ts: i64, user: Text) !void {
    try app.hub.receiveAt(ts, plain, user, "m.poll.end", "{\"m.relates_to\":{\"rel_type\":\"m.reference\",\"event_id\":\"$event1\"},\"m.text\":[{\"body\":\"over\"}]}");
}

/// Waits until the synced poll has the last vote.
fn settled(app: *App) !void {
    try app.settled();
    app.frame();
}

test "create a poll, vote, change the vote and take it back with a second click" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;

    try press(t, "More to send");
    try press(t, "Create poll");
    try expect(t.hasText("Create a poll"));
    // Without a question and two options, there is nothing to send.
    try press(t, "Create poll");
    try expectEqual(1, app.hub.events.items.len);
    fill(ws, " Lunch? ", &.{ "Pizza", "Pizza", "" });
    app.frame();
    try expect(t.hasText("This option is there twice."));
    try press(t, "Create poll");
    try expectEqual(1, app.hub.events.items.len);
    ws.polls.answers[1].set("Soup");
    app.frame();
    try press(t, "Add option");
    try expectEqual(4, ws.polls.count);
    try press(t, "Remove option 4");
    try press(t, "Create poll");

    const start = try app.sent(2);
    try expectEqualStrings("m.poll.start", app.hub.events.items[1].value.object.get("type").?.string);
    try contains(start, "\"kind\":\"m.disclosed\",\"max_selections\":1,\"question\":{\"m.text\":[{\"body\":\"Lunch?\"}]}");
    // For clients without polls.
    try contains(start, "\"m.text\":[{\"body\":\"Lunch?\\n1. Pizza\\n2. Soup\"}],\"org.matrix.msc1767.text\":\"Lunch?\\n1. Pizza\\n2. Soup\"");
    try waitFor(t, "Poll: Lunch?");
    try expect(ws.polls.open == null and t.hasText("No votes yet"));

    try waitFor(t, "Pizza, 0 votes, 0%");
    try press(t, "Pizza, 0 votes, 0%");
    // At once, before the server has it.
    try expect(find(t, "Pizza, 1 vote, 100%").?.selected and t.hasText("1 vote · You voted"));
    try contains(try app.sent(3), "\"m.relates_to\":{\"rel_type\":\"m.reference\",\"event_id\":\"$event1\"},\"m.selections\":[\"");
    try settled(&app);
    try press(t, "Soup, 0 votes, 0%");
    _ = try app.sent(4);
    try settled(&app);
    try expect(find(t, "Soup, 1 vote, 100%").?.selected and !find(t, "Pizza, 0 votes, 0%").?.selected);
    // A second click on the chosen answer takes the vote back.
    try press(t, "Soup, 1 vote, 100%");
    try contains(try app.sent(5), "\"m.selections\":[]");
    try settled(&app);
    try expect(t.hasText("No votes yet") and !find(t, "Soup, 0 votes, 0%").?.selected);
}

test "a vote that fails is taken back on the card and can be sent again" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try app.hub.receive(plain, bob, "m.poll.start", pollStart("m.disclosed"));
    try waitFor(t, "Tea, 0 votes, 0%");
    app.hub.fault = .{ .match = "send/m.poll.response", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try press(t, "Tea, 0 votes, 0%");
    try app.waitText("Retry");
    try expect(t.containsText("Could not save your vote") and find(t, "Tea, 0 votes, 0%") != null);
    try app.click("Retry");
    _ = try app.sent(3);
    try settled(&app);
    try expect(find(t, "Tea, 1 vote, 100%").?.selected);
}

test "an undisclosed poll shows no counts until it ends, and only votes before the end count" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try app.hub.receiveAt(1_000, plain, bob, "m.poll.start", pollStart("m.poll.undisclosed"));
    try vote(&app, 2_000, bob, "[\"m\"]");
    // The later one of a user counts.
    try vote(&app, 2_500, carol, "[\"m\"]");
    try vote(&app, 3_000, carol, "[\"t\"]");
    try app.waitText("2 votes");
    try expect(t.hasText(hidden));
    for ([_]Text{ "Tea", "Milk" }) |answer| try expect(find(t, answer) != null);
    try expect(!t.containsText("%"));
    // Only its creator can edit it, and only the creator or a moderator can end it.
    try expect(find(t, "Edit poll") == null and find(t, "End poll") == null);
    try end(&app, 3_500, carol);
    try press(t, "Tea");
    try app.waitText("3 votes · You voted");
    try expect(t.hasText(hidden) and find(t, "Tea").?.selected and !t.containsText("%"));
    _ = try app.sent(7);

    // Between the votes of the others and that of alice, which was sent just now.
    try vote(&app, 5_000, bob, "[\"t\"]");
    try end(&app, 4_000, bob);
    try app.waitText("Poll ended");
    try waitFor(t, "Tea, 1 vote, 50%");
    try waitFor(t, "Milk, 1 vote, 50%");
    try expect(!t.hasText(hidden));
    try expect(t.hasText("Poll ended · 2 votes · Winner: Tea and Milk (1 vote each)"));
    // Nothing happens on a click any more.
    try press(t, "Tea, 1 vote, 50%");
    try expectEqual(9, app.hub.events.items.len);
}

test "the votes of an ignored user do not count" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.hub.receiveAt(1_000, plain, bob, "m.poll.start", pollStart("m.disclosed"));
    try vote(&app, 2_000, bob, "[\"m\"]");
    try vote(&app, 2_000, carol, "[\"t\"]");
    try waitFor(&app.tester, "Tea, 1 vote, 50%");
    try ignore(&app.hub, carol);
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    try waitFor(&app.tester, "Tea, 0 votes, 0%");
    try waitFor(&app.tester, "Milk, 1 vote, 100%");
}

test "the creator edits a poll, votes stay with their answer, and ends it with a summary" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.hub.receiveAt(1_000, plain, alice, "m.poll.start", pollStart("m.disclosed"));
    try vote(&app, 2_000, bob, "[\"t\"]");
    try waitFor(t, "Tea, 1 vote, 100%");
    try press(t, "Edit poll");
    try expectEqualStrings("Drink?", ws.polls.question.text());
    try expectEqualStrings("Milk", ws.polls.answers[1].text());
    ws.polls.answers[0].set("Green tea");
    ws.polls.question.set("What to drink?");
    app.frame();
    try press(t, "Save poll");
    const edited = try app.sent(4);
    try contains(edited, "\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$event1\"}");
    try contains(edited, "\"m.id\":\"t\",\"m.text\":[{\"body\":\"Green tea\"}]");
    try waitFor(t, "Poll: What to drink?");
    try waitFor(t, "Green tea, 1 vote, 100%");
    // An edit of somebody else changes nothing.
    try app.hub.receiveAt(9_000_000_000_000, plain, bob, "m.poll.start", "{\"m.new_content\":" ++ comptime pollStart("m.disclosed") ++ ",\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$event1\"}}");
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    try app.waitText("news");
    try expect(find(t, "Poll: What to drink?") != null);

    // Asks first, and Escape is a way out.
    try press(t, "End poll");
    try expect(t.hasText("End this poll?"));
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try expect(!t.hasText("End this poll?"));
    try expectEqual(6, app.hub.events.items.len);
    try press(t, "End poll");
    try press(t, "End poll");
    const ended = try app.sent(7);
    try expectEqualStrings("m.poll.end", app.hub.events.items[6].value.object.get("type").?.string);
    try contains(ended, "\"m.relates_to\":{\"rel_type\":\"m.reference\",\"event_id\":\"$event1\"},\"m.text\":[{\"body\":\"The poll has ended. Top answer: Green tea (1 vote)\"}]");
    try contains(ended, "\"m.poll.results\":{\"t\":1,\"m\":0}");
    try app.waitText("Poll ended · 1 vote · Winner: Green tea (1 vote)");
    try expect(find(t, "Edit poll") == null and find(t, "End poll") == null);
}

test "the dialog keeps what was typed when the server refuses, and a second try sends the same event" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try press(t, "More to send");
    try press(t, "Create poll");
    fill(ws, "Lunch?", &.{ "Pizza", "Soup" });
    app.frame();
    // The answer gets lost after the server took it.
    app.hub.fault = .{ .match = "send/m.poll.start", .status = "502 Bad Gateway", .after = true };
    try press(t, "Create poll");
    for (0..4000) |_| {
        app.frame();
        if (ws.polls.failure != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expect(t.containsText("Could not create the poll"));
    try expectEqualStrings("Lunch?", ws.polls.question.text());
    try press(t, "Create poll");
    for (0..4000) |_| {
        app.frame();
        if (ws.polls.open == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expectEqual(2, app.hub.events.items.len);
}

test "the poll card and dialog fit every theme and width" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    ws.side_panel_open = false;
    try app.hub.receiveAt(1_000, plain, alice, "m.poll.start", pollStart("m.disclosed"));
    try vote(&app, 2_000, bob, "[\"t\"]");
    try waitFor(t, "Tea, 1 vote, 100%");
    for (0..design.presets.len) |preset| for ([_]f32{ 1440, 1040, 700, 375 }) |width| {
        app.state.gallery.preset = preset;
        t.resize(width, 720);
        ws.show_room = true;
        app.frame();
        for ([_]Text{ "Poll: Drink?", "Tea, 1 vote, 100%", "Milk, 0 votes, 0%", "Edit poll", "End poll" }) |label| {
            const rect = (find(t, label) orelse return error.Missing).rect;
            try expect(rect.w > 0 and rect.x >= 0 and rect.x + rect.w <= width);
        }
        // By the button of the composer, which a narrow window has too.
        try press(t, "More to send");
        try press(t, "Create poll");
        fill(ws, "Which of these?", &.{ "One", "Two", "Three" });
        app.frame();
        for ([_]Text{ "Close (Escape)", "Remove option 1", "Show while open", "Hide until it ends", "Cancel", "Create poll" }) |label| {
            const rect = (find(t, label) orelse return error.Missing).rect;
            try expect(rect.x >= 0 and rect.x + rect.w <= width);
        }
        while (ws.polls.count < Inbox.Polls.max_answers) {
            ws.polls.count += 1;
            app.frame();
        }
        try expect(find(t, "Add option") == null and t.hasText("A poll has at most 20 options."));
        const button = find(t, "Create poll").?.rect;
        try expect(button.y + button.h <= 720);
        try press(t, "Cancel");
        try expect(ws.polls.open == null);
    };
}

test "the thread panel shows the poll that a thread is about" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receive(plain, bob, "m.poll.start", pollStart("m.disclosed"));
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"in thread\",\"m.relates_to\":{\"rel_type\":\"m.thread\",\"event_id\":\"$event1\"}}");
    try app.waitText("1 reply");
    ws.setActiveThreadRoot("$event1");
    ws.side_panel_open = true;
    ws.side_panel_tab = .threads;
    app.frame();
    // In the room, in the panel, and as the title of the thread there and in the list of rooms.
    try expectEqual(4, app.shown("Drink?"));
}

test "the command palette opens the dialog" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.command_palette_open = true;
    ws.command_query.set("poll");
    app.frame();
    try app.click("Create poll…");
    try expect(!ws.command_palette_open and app.tester.hasText("Create a poll"));
}

test "a poll in an encrypted room is made, voted on, edited and ended only as ciphertext" {
    if (!Inbox.Crypto.enabled) return error.SkipZigTest;
    var hub: TestHomeserver = undefined;
    try encryption.startHub(&hub);
    defer hub.deinit();
    var a: encryption.Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    const t = &a.tester;
    const ws = &a.state.workspace;
    try a.waitText(encryption.room);
    for (0..4000) |_| {
        a.frame();
        if (ws.worker.crypto.getStatus() == .ready) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try waitFor(t, "More to send");
    try press(t, "More to send");
    try press(t, "Create poll");
    fill(ws, "Hidden question?", &.{ "Secret tea", "Secret milk" });
    a.frame();
    try press(t, "Create poll");
    try waitFor(t, "Poll: Hidden question?");
    try waitFor(t, "Secret tea, 0 votes, 0%");
    const tea = try std.testing.allocator.dupe(u8, for (ws.reader.messages.items) |m| {
        if (m.poll) |poll| break poll.answers[0].id;
    } else return error.NoPoll);
    defer std.testing.allocator.free(tea);
    try press(t, "Secret tea, 0 votes, 0%");
    for (0..4000) |_| {
        a.frame();
        if (ws.message_actions.ops.items.len == 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NotSettled;
    try expect(find(t, "Secret tea, 1 vote, 100%").?.selected);

    try press(t, "Edit poll");
    ws.polls.question.set("Hidden and edited?");
    a.frame();
    try press(t, "Save poll");
    try waitFor(t, "Poll: Hidden and edited?");
    try press(t, "End poll");
    try press(t, "End poll");
    try a.waitText("Poll ended · 1 vote · Winner: Secret tea (1 vote)");

    for ([_]Text{ "m.poll", "msc3381", "Hidden", "Secret", "m.selections", tea }) |secret| try hub.expectNeverReceived(secret);
    try expectEqual(4, hub.count("/send/m.room.encrypted/"));
    try expect(!try @import("client/tests.zig").dirContains(a.tmp.dir, "Hidden question?"));
}
