//! Headless user flows of read receipts, spoilers, the source of a message and reports against the
//! loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const MessageText = @import("ui/MessageText.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const encryption = @import("encryption_test.zig");
const relations = @import("relations_test.zig");
const polls = @import("polls_test.zig");
const lastBody = @import("moderation_test.zig").lastBody;
const App = relations.App;
const find = polls.find;
const press = polls.press;
const waitFor = polls.waitFor;
const plain = relations.plain;
const bob = relations.bob;
const alice = "@alice:matrix.test";
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

fn say(app: *App, body: Text) !void {
    var buffer: [256]u8 = undefined;
    try app.hub.receiveMessage(plain, bob, try std.fmt.bufPrint(&buffer, "{{\"msgtype\":\"m.text\",\"body\":\"{s}\"}}", .{body}));
    try app.waitText(body);
}

fn read(app: *App, event_id: Text, user: Text, ts: u32) !void {
    var buffer: [256]u8 = undefined;
    try app.hub.receiveReceipt(plain, try std.fmt.bufPrint(&buffer, "{{\"{s}\":{{\"m.read\":{{\"{s}\":{{\"ts\":{d}}}}}}}}}", .{ event_id, user, ts }));
}

/// Whether the readers show under the text and over the next one.
fn isUnder(t: *ui.Tester, label: Text, above: Text, below: ?Text) bool {
    const y = (find(t, label) orelse return false).rect.y;
    if (y <= t.findText(above).?.y) return false;
    return if (below) |text| y < t.findText(text).?.y else true;
}

fn waitUnder(app: *App, label: Text, above: Text, below: ?Text) !void {
    for (0..4000) |_| {
        app.frame();
        if (isUnder(&app.tester, label, above, below)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("not under {s}: {s}\n", .{ above, label });
    return error.Timeout;
}

test "a reader shows at the last message they read and moves on, without the own and ignored users" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try app.hub.setState(plain, "m.room.member", bob, bob, "{\"membership\":\"join\",\"displayname\":\"Robert\"}");
    try say(&app, "second");
    try read(&app, "$event0", bob, 100);
    try waitUnder(&app, "Seen by Robert", "from bob", "second");
    try read(&app, "$event1", bob, 200);
    try waitUnder(&app, "Seen by Robert", "second", null);
    // An older one that comes late moves nobody back, and the own one never shows.
    try read(&app, "$event0", bob, 150);
    try read(&app, "$event1", alice, 300);
    try say(&app, "third");
    try expect(isUnder(t, "Seen by Robert", "second", "third"));
    // An event without a row is part of the message before it.
    try app.hub.receive(plain, bob, "m.reaction", "{\"m.relates_to\":{\"rel_type\":\"m.annotation\",\"event_id\":\"$event0\",\"key\":\"👍\"}}");
    try read(&app, "$event3", bob, 400);
    try waitUnder(&app, "Seen by Robert", "third", null);

    try read(&app, "$event2", "@eve:matrix.test", 350);
    try waitFor(t, "Seen by Robert, eve");
    try polls.ignore(&app.hub, "@eve:matrix.test");
    try say(&app, "fourth");
    try waitFor(t, "Seen by Robert");
}

test "four readers show and the rest is a number, with all names in the description" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    app.state.workspace.side_panel_open = false;
    inline for (.{ "ann", "ben", "cat", "dan", "eli", "fay" }, 1..) |name, ts| try read(&app, "$event0", "@" ++ name ++ ":matrix.test", ts);
    const label = "Seen by fay, eli, dan, cat, ben, ann";
    try waitFor(t, label);
    try expect(t.hasText("+2"));
    for (0..design.presets.len) |preset| for ([_]f32{ 1440, 1040, 700, 375 }) |width| {
        app.state.gallery.preset = preset;
        t.resize(width, 720);
        app.state.workspace.show_room = true;
        app.frame();
        const rect = (find(t, label) orelse return error.Missing).rect;
        // At the right of the conversation.
        try expect(rect.w >= 4 * 16 and rect.x > t.findText("from bob").?.x and rect.x + rect.w <= width);
    };
    const rect = find(t, label).?.rect;
    t.moveTo(rect.x + 4, rect.y + 4);
    t.advance(2);
    try expectEqualStrings(label, t.tooltipText().?);
}

/// How light a color is, as WCAG 2 counts it.
fn luminance(color: ui.Color) f32 {
    var sum: f32 = 0;
    for ([_]f32{ color.r, color.g, color.b }, [_]f32{ 0.2126, 0.7152, 0.0722 }) |part, weight| {
        sum += weight * (if (part <= 0.04045) part / 12.92 else std.math.pow(f32, (part + 0.055) / 1.055, 2.4));
    }
    return sum;
}

test "a spoiler hides its text until a click, and again after another" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"The end: (ending) he <wins> and (x) more\",\"format\":\"org.matrix.custom.html\"," ++
        "\"formatted_body\":\"The end: <span data-mx-spoiler=\\\"the &quot;end&quot;\\\">he &lt;wins&gt;</span> and <span data-mx-spoiler>more</span>\"}");
    const both = "The end: \u{a0}Spoiler: the \"end\"\u{a0} and \u{a0}Spoiler\u{a0}";
    try app.waitText(both);
    try expect(!t.containsText("<wins>") and !t.containsText("more"));
    const first = "\u{a0}Spoiler: the \"end\"\u{a0}, Show spoiler 1";
    try expect(find(t, first) != null and find(t, "\u{a0}Spoiler\u{a0}, Show spoiler 2") != null);
    for (0..design.presets.len) |preset| for ([_]f32{ 1160, 375 }) |width| {
        app.state.gallery.preset = preset;
        t.resize(width, 720);
        ws.show_room = true;
        app.frame();
        for (t.ctx.nodes.items) |node| if (node.content == .text and std.mem.eql(u8, node.content.text.str, both)) {
            const span = node.content.text.spans[0];
            const a = luminance(span.color.?);
            const b = luminance(span.background.?);
            try expect((@max(a, b) + 0.05) / (@min(a, b) + 0.05) >= 7);
        };
    };
    t.resize(1160, 720);
    app.frame();

    // Neither the search in the room nor the menu gives it away.
    ws.find.open();
    ws.find.query.set("wins");
    app.frame();
    try expect(!t.containsText("1 of 1"));
    ws.find.close();
    app.frame();
    try app.act(both, "Copy text");
    try expectEqualStrings("The end: [Spoiler: the \"end\"] and [Spoiler]", t.clipboard.items);
    try app.act(both, "Reply");
    try expect(t.containsText("[Spoiler: the \"end\"]") and !t.containsText("<wins>"));
    try app.click("Cancel");

    try press(t, first);
    try expect(t.hasText("The end: he <wins> and \u{a0}Spoiler\u{a0}"));
    try press(t, "he <wins>, Hide spoiler 1");
    try expect(t.hasText(both));
}

test "a spoiler of the slash command arrives as one, and cannot be edited into the open" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    app.draft(plain).set("/spoiler the <b>butler</b> did it");
    app.frame();
    try app.click("Send");
    try App.expectContains(try app.sent(2), "<span data-mx-spoiler>the &lt;b&gt;butler&lt;/b&gt; did it</span>");
    try app.synced("\u{a0}Spoiler\u{a0}");
    try expect(!t.containsText("butler"));
    try app.actions("\u{a0}Spoiler\u{a0}");
    try expect(t.hasText("Delete") and !t.hasText("Edit") and !t.hasText("Forward") and !t.hasText("Report…"));
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try press(t, "\u{a0}Spoiler\u{a0}, Show spoiler 1");
    try expect(t.containsText("butler"));
}

test "the source of a message shows its JSON without secrets, copies it and closes with Escape" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"look\",\"org.example\":{\"access_token\":\"do-not-show\"}}");
    try app.synced("look");
    for (0..design.presets.len) |preset| for ([_]f32{ 1160, 375 }) |width| {
        app.state.gallery.preset = preset;
        t.resize(1160, 720);
        app.frame();
        try app.act("look", "View source");
        t.resize(width, 720);
        try app.waitText("Event, as the server has it");
        try expect(t.containsText("\"event_id\": \"$event1\"") and t.containsText("\"body\": \"look\""));
        try expect(!t.containsText("do-not-show") and !t.hasText("Decrypted event"));
        for ([_]Text{ "Copy JSON", "Done", "Close (Escape)" }) |label| {
            const rect = (find(t, label) orelse return error.Missing).rect;
            try expect(rect.x >= 0 and rect.x + rect.w <= width and rect.y + rect.h <= 720);
        }
        try press(t, "Copy JSON");
        const copy = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, t.clipboard.items, .{});
        defer copy.deinit();
        try expectEqualStrings("look", copy.value.object.get("content").?.object.get("body").?.string);
        try expect(std.mem.find(u8, t.clipboard.items, "do-not-show") == null);
        _ = t.shortcut(.{ .key = ui.Shortcut.escape });
        app.frame();
        try expect(!ws.source.is_open and !t.hasText("Message source"));
    };
}

test "the source of an encrypted message has both events and no key" {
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
    ws.draftFor(encryption.room).?.set("for us only");
    a.frame();
    try press(t, "Send");
    for (0..4000) |_| {
        a.frame();
        const list = ws.reader.messages.items;
        if (list.len > 0 and list[list.len - 1].delivery == .synced) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    const rect = (find(t, "Message actions") orelse return error.Missing).rect;
    t.secondaryClick(rect.x - 40, rect.y + 6);
    a.frame();
    // The menu is one element for `find`.
    try t.clickText("View source");
    a.frame();
    try a.waitText("Decrypted event");
    try expect(t.hasText("Encrypted event, as the server has it") and t.containsText("\"body\": \"for us only\"") and t.containsText("\"ciphertext\": "));
    try press(t, "Copy JSON");
    const copy = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, t.clipboard.items, .{});
    defer copy.deinit();
    try expectEqualStrings("m.room.message", copy.value.object.get("decrypted").?.object.get("type").?.string);
    try expectEqualStrings("m.room.encrypted", copy.value.object.get("encrypted").?.object.get("type").?.string);
    for ([_]Text{ "session_key", "tok-A", "ref-A" }) |secret| try expect(std.mem.find(u8, t.clipboard.items, secret) == null);
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    a.frame();
    try expect(!ws.source.is_open);
}

const report_event = "POST /_matrix/client/v3/rooms/%21plain%3Amatrix.test/report/%24event0";
const report_user = "POST /_matrix/client/v3/users/%40bob%3Amatrix.test/report";

test "a message is reported with a reason, a refusal shows in the dialog, and the own one has no report" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.act("from bob", "Report…");
    try expect(t.hasText("Report message"));
    ws.report.reason.set(" spam ");
    app.frame();
    app.hub.fault = .{ .match = "/report/", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try press(t, "Report");
    for (0..4000) |_| {
        app.frame();
        if (ws.report.failure != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expect(t.containsText("Could not send the report") and ws.report.user_id != null);
    try expectEqualStrings(" spam ", ws.report.reason.text());
    try press(t, "Report");
    try app.waitText("Report sent to the administrators of your homeserver");
    try expect(ws.report.user_id == null);
    try expectEqual(2, app.hub.count(report_event));
    try expectEqualStrings("{\"reason\":\"spam\"}", try lastBody(&app.hub, report_event));

    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    try app.synced("mine");
    try app.actions("mine");
    try expect(t.hasText("View source") and !t.hasText("Report…"));
}

test "a user is reported from their card without a reason, and nobody can report themselves" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    ws.moderation.open(&t.ctx, alice);
    app.frame();
    try expect(t.hasText("Copy ID") and find(t, "Report user…") == null);
    ws.moderation.open(&t.ctx, bob);
    app.frame();
    try press(t, "Report user…");
    try expect(t.hasText("Report user") and ws.moderation.member == null);
    for (0..design.presets.len) |preset| for ([_]f32{ 1440, 700, 375 }) |width| {
        app.state.gallery.preset = preset;
        t.resize(width, 720);
        app.frame();
        for ([_]Text{ "Cancel", "Report", "Close (Escape)" }) |label| {
            const rect = (find(t, label) orelse return error.Missing).rect;
            try expect(rect.x >= 0 and rect.x + rect.w <= width);
        }
    };
    t.resize(1160, 720);
    app.frame();
    try press(t, "Report");
    try app.waitText("Report sent to the administrators of your homeserver");
    try expectEqual(1, app.hub.count(report_user));
    try expect(std.mem.find(u8, try lastBody(&app.hub, report_user), "\"reason\":\"\"") != null or std.mem.eql(u8, "{}", try lastBody(&app.hub, report_user)));
}
