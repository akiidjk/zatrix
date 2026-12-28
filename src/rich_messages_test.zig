//! Headless user flows of formulas, custom emojis and stickers against the loopback homeserver, in plain
//! and, with `-Dcrypto`, in encrypted rooms.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const encryption = @import("encryption_test.zig");
const relations = @import("relations_test.zig");
const polls = @import("polls_test.zig");
const App = relations.App;
const contains = App.expectContains;
const find = polls.find;
const press = polls.press;
const waitFor = polls.waitFor;
const plain = relations.plain;
const other = relations.other;
const bob = relations.bob;
const alice = "@alice:matrix.test";
const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Text = []const u8;

fn png() ![]u8 {
    var pixels: [16 * 8 * 4]u8 = @splat(0x7f);
    return ui.png.encode(gpa, .{ .bytes = &pixels, .width = 16, .height = 8 });
}

fn accountData(hub: *TestHomeserver, comptime kind: Text, content: Text) !void {
    hub.mutex.lockUncancelable(io);
    defer hub.mutex.unlock(io);
    const a = hub.arena.allocator();
    try hub.account_data.put(a, "user/%40alice%3Amatrix.test/account_data/" ++ kind, try std.json.parseFromSliceLeaky(std.json.Value, a, content, .{ .allocate = .alloc_always }));
}

/// Gives alice a pack with an emoji and a sticker, and waits until they are there.
fn addPack(app: *App, url: Text) !void {
    const content = try std.fmt.allocPrint(gpa,
        \\{{"pack":{{"display_name":"Cats"}},"images":{{
        \\"cat_wave":{{"url":"{s}","body":"A cat waves","usage":["emoticon"]}},
        \\"nap":{{"url":"{s}","body":"A cat naps","usage":["sticker"],"info":{{"w":16,"h":8,"mimetype":"image/png","size":80}}}}}}}}
    , .{ url, url });
    defer gpa.free(content);
    try accountData(&app.hub, "im.ponies.user_emotes", content);
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.state.workspace.worker.rooms.packs.len > 0) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.NoPack;
}

test "formulas that others send show as text to read, and the own ones go out as math" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    try app.hub.receiveMessage(plain, bob,
        \\{"msgtype":"m.text","body":"so $x^2$","format":"org.matrix.custom.html","formatted_body":"so <span data-mx-maths=\"x^2\"><code>x^2</code></span><div data-mx-maths=\"\\frac{a}{b} \\leq \\pi\">a/b</div>"}
    );
    try app.waitText("so x²");
    try app.waitText("a/b ≤ π");
    try expect(find(&app.tester, "Formula: \\frac{a}{b} \\leq \\pi") != null);
    // Dollars of others are money.
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"$a or b$\"}");
    try app.waitText("$a or b$");

    _ = app.draft(plain);
    app.state.workspace.draftFor(plain).?.focus();
    app.frame();
    app.enter("Euler: $e^{i\\pi}=-1$");
    // At once, before the server has it.
    try app.waitText("Euler: e^(iπ) = −1");
    const content = try app.sent(4);
    try contains(content, "\"body\":\"Euler: $e^{i\\\\pi}=-1$\"");
    try contains(content, "<span data-mx-maths=\\\"e^{i\\\\pi}=-1\\\"><code>e^{i\\\\pi}=-1</code></span>");
    try app.synced("Euler: e^(iπ) = −1");

    try app.useTool("so x²", "Reply to message");
    app.enter("$$y_1$$");
    try contains(try app.sent(5), "\"formatted_body\":\"<div data-mx-maths=\\\"y_1\\\"><code>y_1</code></div>\"");
    try app.waitText("y₁");
}

test "custom emojis load in the message, and a known shortcode is sent as one" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const bytes = try png();
    defer gpa.free(bytes);
    const url = try app.hub.addMedia(bytes);
    const message = try std.fmt.allocPrint(gpa, "{{\"msgtype\":\"m.text\",\"body\":\"hey :dog:\",\"format\":\"org.matrix.custom.html\",\"formatted_body\":\"hey <img data-mx-emoticon src=\\\"{s}\\\" alt=\\\":dog:\\\">\"}}", .{url});
    defer gpa.free(message);
    try app.hub.receiveMessage(plain, bob, message);
    try waitFor(&app.tester, ":dog:");
    const image = find(&app.tester, ":dog:").?;
    try expectEqual(.image, image.role);
    try expect(image.rect.w > 0 and app.hub.count("/thumbnail/matrix.test/media0") == 1);

    try addPack(&app, url);
    app.state.workspace.draftFor(plain).?.focus();
    app.frame();
    app.enter("hi :cat_wave: :nap: :x:");
    const content = try app.sent(3);
    try contains(content, "\"body\":\"hi :cat_wave: :nap: :x:\"");
    try contains(content, "\"formatted_body\":\"<p>hi <img data-mx-emoticon src=\\\"mxc://matrix.test/media0\\\" alt=\\\":cat_wave:\\\" title=\\\":cat_wave:\\\" height=\\\"32\\\"> :nap: :x:</p>\"");
}

test "packs come from the open room and from rooms that are turned on everywhere" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    try app.hub.setState(plain, "im.ponies.room_emotes", "", bob, "{\"images\":{\"here\":{\"url\":\"mxc://a.test/1\"}}}");
    try app.hub.setState(other, "m.room.image_pack", "far", bob, "{\"pack\":{\"display_name\":\"Far\"},\"images\":{\"far\":{\"url\":\"mxc://a.test/2\"}}}");
    try accountData(&app.hub, "im.ponies.emote_rooms", "{\"rooms\":{\"" ++ other ++ "\":{\"far\":{}},\"!gone:x\":{\"\":{}},\"" ++ plain ++ "\":{}}}");
    const worker = &app.state.workspace.worker;
    for (0..4000) |_| {
        app.tester.settle(0.05);
        const room = for (worker.rooms.items) |room| {
            if (std.mem.eql(u8, room.id, plain)) break room;
        } else continue;
        if (worker.rooms.packs.len == 1 and room.packs.len == 1) {
            try std.testing.expectEqualStrings("Far", worker.rooms.packs[0].name.?);
            try std.testing.expectEqualStrings("here", room.packs[0].images[0].shortcode);
            // Without a name, it has that of the room.
            return std.testing.expectEqualStrings(plain, room.packs[0].name.?);
        }
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.NoPacks;
}

test "a sticker from the picker is sent as one, and shows without the look of a file" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const t = &app.tester;
    const bytes = try png();
    defer gpa.free(bytes);
    try addPack(&app, try app.hub.addMedia(bytes));

    try press(t, "Insert emoji");
    try app.click("Stickers");
    try waitFor(t, "A cat naps");
    // Its emoji is none.
    try expect(find(t, "A cat waves") == null);
    try expect(app.tester.hasText("Cats"));
    t.typeText("dog");
    app.frame();
    try expect(app.tester.hasText("No sticker found"));
    t.key(.backspace);
    t.key(.backspace);
    t.key(.backspace);
    t.typeText("NAP");
    app.frame();
    t.key(.enter);
    app.frame();
    const content = try app.sent(2);
    try contains(content, "\"body\":\"A cat naps\"");
    try contains(content, "\"url\":\"mxc://matrix.test/media0\"");
    try contains(content, "\"mimetype\":\"image/png\"");
    try expect(std.mem.find(u8, content, "msgtype") == null and std.mem.find(u8, content, "filename") == null);
    try expectEqual(1, app.hub.count("/send/m.sticker/"));
    // The picture is on the server already.
    try expectEqual(0, app.hub.count("/media/v3/upload"));
    try waitFor(t, "Sticker: A cat naps");
    const box = find(t, "Sticker: A cat naps").?.rect;
    try expectEqual(16, box.w);
    try expectEqual(8, box.h);
    try expect(!app.tester.hasText("A cat naps · image/png · 80 B"));
}

test "a sticker or emoji goes only to the room that it was chosen in" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const ws = &app.state.workspace;
    // Chosen in the frame before the room changes, or for a room that is not the open one.
    for ([_]struct { chosen_in: Text, next: Text }{ .{ .chosen_in = plain, .next = other }, .{ .chosen_in = plain, .next = other }, .{ .chosen_in = other, .next = plain } }, 0..) |case, index| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const chosen_in = try arena.allocator().dupe(u8, case.chosen_in);
        ws.message_actions.sticker = .{ .room = chosen_in, .image = .{ .shortcode = "nap", .url = "mxc://matrix.test/none", .body = "A cat naps" }, .arena = arena };
        if (index != 1) {
            ws.message_actions.insert = .{ .pane = .room, .text = try std.heap.c_allocator.dupe(u8, ":cat_wave: ") };
            ws.pending_select = try std.heap.c_allocator.dupe(u8, case.next);
        }
        app.frame();
        try std.testing.expectEqualStrings(case.next, ws.selected.?);
        try expect(ws.message_actions.sticker == null and ws.message_actions.insert == null);
        try std.testing.expectEqualStrings("", ws.draftFor(case.next).?.text());
    }
    ws.draftFor(plain).?.focus();
    app.frame();
    app.enter("done");
    _ = try app.sent(2);
    try expectEqual(0, app.hub.count("/send/m.sticker/"));
}

test "of two emojis with one name, the one that was chosen is sent" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const t = &app.tester;
    try app.hub.setState(plain, "im.ponies.room_emotes", "", bob, "{\"images\":{\"cat_wave\":{\"url\":\"mxc://matrix.test/none\"}}}");
    try addPack(&app, "mxc://matrix.test/none2");
    for (0..4000) |_| {
        t.settle(0.05);
        if (app.state.workspace.worker.rooms.items.len > 0) {
            const ready = for (app.state.workspace.worker.rooms.items) |room| {
                if (std.mem.eql(u8, room.id, plain)) break room.packs.len == 1;
            } else false;
            if (ready) break;
        }
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NoPacks;
    for ([_]Text{ "none2", "none" }, 0..) |media, index| {
        app.state.workspace.draftFor(plain).?.set("");
        try press(t, "Insert emoji");
        // The picker keeps its tab.
        if (index == 0) try app.click("Custom emoji");
        app.frame();
        for (0..index) |_| {
            t.key(.right);
            app.frame();
        }
        t.key(.enter);
        app.frame();
        try app.click("Send");
        const content = try app.sent(2 + index);
        const wanted = try std.fmt.allocPrint(gpa, "<img data-mx-emoticon src=\\\"mxc://matrix.test/{s}\\\" alt=\\\":cat_wave:\\\"", .{media});
        defer gpa.free(wanted);
        try contains(content, wanted);
    }
}

test "a sticker keeps its place while it loads, and one that is damaged shows what it says" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    try app.hub.receive(plain, bob, "m.sticker", "{\"body\":\"Big hug\",\"url\":\"mxc://matrix.test/none\",\"info\":{\"w\":400,\"h\":200,\"mimetype\":\"image/png\"}}");
    try waitFor(&app.tester, "Sticker: Big hug");
    const box = find(&app.tester, "Sticker: Big hug").?.rect;
    try expectEqual(192, box.w);
    try expectEqual(96, box.h);
    try app.hub.receive(plain, bob, "m.sticker", "{\"body\":\"No picture\",\"url\":\"https://spy.example/x\"}");
    try app.waitText("No picture");
}

test "the arrow keys choose a custom emoji for the text and for a reaction" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const t = &app.tester;
    const bytes = try png();
    defer gpa.free(bytes);
    const url = try app.hub.addMedia(bytes);
    const pack = try std.fmt.allocPrint(gpa, "{{\"images\":{{\"one\":{{\"url\":\"mxc://matrix.test/none\"}},\"two\":{{\"url\":\"{s}\"}}}}}}", .{url});
    defer gpa.free(pack);
    try accountData(&app.hub, "im.ponies.user_emotes", pack);
    for (0..4000) |_| {
        t.settle(0.05);
        if (app.state.workspace.worker.rooms.packs.len > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NoPack;

    try press(t, "Insert emoji");
    try app.click("Custom emoji");
    try expect(t.hasText("Your pack"));
    t.key(.right);
    app.frame();
    try expect(find(t, "two").?.selected);
    t.key(.enter);
    app.frame();
    try std.testing.expectEqualStrings(":two: ", app.draft(plain).text());

    try app.useTool("from bob", "Add reaction");
    t.key(.right);
    app.frame();
    t.key(.enter);
    app.frame();
    const content = try app.sent(2);
    try contains(content, "\"key\":\"mxc://matrix.test/media0\"");
    try contains(content, "\"shortcode\":\"two\"");
    try waitFor(t, "two 1");
    try app.waitText("1");
    // Once more takes it back.
    try app.settled();
    try press(t, "two 1");
    try app.waitRequests("/redact/", 1);
}

test "a sticker goes to an encrypted room only as ciphertext, and shows there" {
    if (!Inbox.Crypto.enabled) return error.SkipZigTest;
    var hub: TestHomeserver = undefined;
    try encryption.startHub(&hub);
    defer hub.deinit();
    const bytes = try png();
    defer gpa.free(bytes);
    const url = try hub.addMedia(bytes);
    const pack = try std.fmt.allocPrint(gpa, "{{\"images\":{{\"nap\":{{\"url\":\"{s}\",\"body\":\"A secret nap\"}}}}}}", .{url});
    defer gpa.free(pack);
    try accountData(&hub, "im.ponies.user_emotes", pack);
    var a: encryption.Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    const t = &a.tester;
    const ws = &a.state.workspace;
    try a.waitText(encryption.room);
    for (0..4000) |_| {
        a.frame();
        if (ws.worker.crypto.getStatus() == .ready and ws.worker.rooms.packs.len > 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try waitFor(t, "Insert emoji");
    try press(t, "Insert emoji");
    try a.click("Stickers");
    try press(t, "A secret nap");
    try waitFor(t, "Sticker: A secret nap");
    try expectEqual(1, hub.count("/send/m.room.encrypted/"));
    try expectEqual(0, hub.count("/send/m.sticker/"));
    try expectEqual(1, hub.count("/media/v3/upload"));
    try hub.expectNeverReceived("A secret nap");
    try hub.expectNeverReceived("m.sticker");
    try hub.expectNeverReceived(bytes);

    ws.draftFor(encryption.room).?.focus();
    a.frame();
    t.typeText(":nap: $x^2$");
    t.key(.enter);
    for (0..4000) |_| {
        a.frame();
        if (hub.count("/send/m.room.encrypted/") == 2) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    for ([_]Text{ ":nap:", "data-mx", "x^2" }) |secret| try hub.expectNeverReceived(secret);
}
