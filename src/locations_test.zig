//! Headless user flows of shared and live locations against the loopback homeserver, in plain and, with
//! `-Dcrypto`, in encrypted rooms.
const std = @import("std");
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const MessageText = @import("ui/MessageText.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const encryption = @import("encryption_test.zig");
const polls = @import("polls_test.zig");
const relations = @import("relations_test.zig");
const App = relations.App;
const contains = App.expectContains;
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

const share_type = "org.matrix.msc3672.beacon_info";
const position_type = "org.matrix.msc3672.beacon";

fn now() i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

/// Starts a share of a user, `ago` milliseconds in the past.
fn share(hub: *TestHomeserver, user: Text, kind: Text, ago: i64, live: bool, timeout: i64) !void {
    var buffer: [256]u8 = undefined;
    hub.state_in_timeline = true;
    hub.state_ts = now() - ago;
    try hub.setState(plain, kind, user, user, try std.fmt.bufPrint(&buffer, "{{\"live\":{},\"timeout\":{d},\"m.asset\":{{\"type\":\"m.self\"}}}}", .{ live, timeout }));
}

fn position(hub: *TestHomeserver, user: Text, kind: Text, id: Text, uri: Text) !void {
    var buffer: [256]u8 = undefined;
    try hub.receiveAt(now(), plain, user, kind, try std.fmt.bufPrint(&buffer, "{{\"m.relates_to\":{{\"rel_type\":\"m.reference\",\"event_id\":\"{s}\"}},\"m.location\":{{\"uri\":\"{s}\"}}}}", .{ id, uri }));
}

fn lastEvent(app: *App) !Text {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const events = app.hub.events.items;
    return std.json.Stringify.valueAlloc(app.hub.arena.allocator(), events[events.len - 1].value, .{});
}

var opened: std.ArrayList(u8) = .empty;

fn remember(url: Text) bool {
    opened.clearRetainingCapacity();
    opened.appendSlice(std.testing.allocator, url) catch return false;
    return true;
}

test "share a place, copy its coordinates and open it in a map" {
    const before = MessageText.open_url;
    MessageText.open_url = remember;
    defer {
        MessageText.open_url = before;
        opened.clearAndFree(std.testing.allocator);
    }
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;

    try press(t, "Share location");
    try expect(t.hasText("A place"));
    try press(t, "Share");
    ws.locations.point.set("45,4642 9,19");
    app.frame();
    try expect(t.containsText("with a decimal point"));
    try press(t, "Share");
    try expectEqual(1, app.hub.events.items.len);
    ws.locations.point.set("45.4642, 9.19");
    ws.locations.description.set(" At the cathedral ");
    app.frame();
    try press(t, "Share");
    const sent = try app.sent(2);
    try contains(sent, "\"msgtype\":\"m.location\",\"body\":\"At the cathedral (geo:45.4642,9.19)\",\"geo_uri\":\"geo:45.4642,9.19\"");
    try contains(sent, "\"org.matrix.msc3488.location\":{\"uri\":\"geo:45.4642,9.19\",\"description\":\"At the cathedral\"},\"org.matrix.msc3488.asset\":{\"type\":\"m.pin\"}");

    try waitFor(t, "Marked place: 45.4642, 9.19");
    try expect(ws.locations.open == null and t.hasText("At the cathedral"));
    // The card takes the place of the text for other clients.
    try expect(!t.containsText("geo:"));
    try press(t, "Copy coordinates");
    try expectEqualStrings("45.4642, 9.19", t.clipboard.items);
    try expectEqual(0, opened.items.len);
    try press(t, "Open in map");
    try expectEqualStrings("https://www.openstreetmap.org/?mlat=45.4642&mlon=9.19#map=16/45.4642/9.19", opened.items);
}

test "places of other clients show, and what is none stays a text" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.location\",\"body\":\"I am here\",\"geo_uri\":\"geo:-1.5,2;u=35\"}");
    try app.hub.receive(plain, bob, "m.location", "{\"m.text\":[{\"body\":\"x\"}],\"m.location\":{\"uri\":\"geo:3,4\",\"description\":\"Harbour\"},\"m.asset\":{\"type\":\"m.pin\"},\"m.ts\":5}");
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.location\",\"body\":\"nowhere on earth\",\"geo_uri\":\"geo:200,2\"}");
    try app.waitText("nowhere on earth");
    try expect(find(t, "Position of the sender: -1.5, 2") != null and t.hasText("Accurate to 35 m"));
    try expect(find(t, "Marked place: 3, 4") != null and t.hasText("Harbour"));
}

test "a live share of somebody else follows its last position and ends when it is stopped" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try share(&app.hub, bob, "m.beacon_info", 60_000, true, 3_600_000);
    try waitFor(t, "Live location: No position yet");
    const id = app.hub.events.items[1].value.object.get("event_id").?.string;
    try position(&app.hub, bob, "m.beacon", id, "geo:1,1");
    try position(&app.hub, bob, position_type, id, "geo:2,2");
    try position(&app.hub, "@eve:matrix.test", "m.beacon", id, "geo:6,6");
    try waitFor(t, "Live location: 2, 2");
    // Only its sender can stop or update it.
    try expect(find(t, "Stop sharing") == null and find(t, "Update position") == null and find(t, "Open in map") != null);
    try share(&app.hub, bob, "m.beacon_info", 0, false, 3_600_000);
    try waitFor(t, "Live location ended: 2, 2");
    try expect(find(t, "Live location: 2, 2") == null);
}

test "a live share is over after its time, also while the window is idle" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try share(&app.hub, bob, share_type, 0, true, 3_000);
    try waitFor(t, "Live location: No position yet");
    try waitFor(t, "Live location ended: No position yet");
}

test "share a live position from the composer, update it and stop" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    app.hub.state_in_timeline = true;
    app.hub.state_ts = now();
    const draft = &ws.drafts.getPtr(plain).?.buffer;
    draft.set("/location 45.4642, 9.19");
    app.frame();
    try app.click("Send");
    try expectEqualStrings("45.4642, 9.19", ws.locations.point.text());
    try expectEqualStrings("", draft.text());
    try press(t, "My live position");
    try press(t, "1 hour");
    // The first position does not arrive, and the second try starts no other share.
    app.hub.fault = .{ .match = "send/" ++ position_type, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try press(t, "Start sharing");
    try app.waitText("Could not share your live location: not allowed. Try again.");
    try press(t, "Start sharing");
    try waitFor(t, "Live location: 45.4642, 9.19");
    try expectEqual(1, app.hub.count("/state/" ++ share_type));
    const started = app.hub.events.items[1].value.object;
    try expectEqualStrings(alice, started.get("state_key").?.string);
    const content = try std.json.Stringify.valueAlloc(app.hub.arena.allocator(), started.get("content").?, .{});
    try contains(content, "\"live\":true,\"timeout\":3600000,\"org.matrix.msc3488.ts\":");
    // The state of a room is never encrypted.
    try expect(std.mem.find(u8, content, "45.4") == null);

    try expect(t.containsText("You share your live location until"));
    try press(t, "Update position");
    ws.locations.point.set("46, 10");
    app.frame();
    try press(t, "Update");
    try waitFor(t, "Live location: 46, 10");
    try contains(try lastEvent(&app), "\"rel_type\":\"m.reference\",\"event_id\":\"$state");

    app.hub.state_ts = now();
    try press(t, "Stop sharing");
    try waitFor(t, "Live location ended: 46, 10");
    try contains(try lastEvent(&app), "\"live\":false");
    try contains(try lastEvent(&app), "\"timeout\":3600000");
    try expect(!t.containsText("You share your live location until") and find(t, "Stop sharing") == null);
    try app.waitText("You no longer share your live location");
}

test "a live share that the room does not allow is told in the dialog" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    ws.locations.create(&t.ctx, plain, "1, 2");
    ws.locations.what = 2;
    app.frame();
    app.hub.fault = .{ .match = "/state/", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try press(t, "Start sharing");
    try app.waitText("Could not share your live location: not allowed. Try again.");
    try expectEqual(1, app.hub.events.items.len);
    try expectEqualStrings("1, 2", ws.locations.point.text());
}

test "the command palette opens the dialog" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.command_palette_open = true;
    ws.command_query.set("location");
    app.frame();
    try app.click("Share location…");
    try expect(!ws.command_palette_open and ws.locations.open != null);
}

test "the thread panel shows the place that a thread is about" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.location\",\"body\":\"x\",\"geo_uri\":\"geo:3,4\"}");
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"in thread\",\"m.relates_to\":{\"rel_type\":\"m.thread\",\"event_id\":\"$event1\"}}");
    try app.waitText("1 reply");
    ws.setActiveThreadRoot("$event1");
    ws.side_panel_open = true;
    ws.side_panel_tab = .threads;
    app.frame();
    try expectEqual(2, app.shown("3, 4"));
}

test "the card and the dialog fit every theme and width" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    ws.side_panel_open = false;
    try share(&app.hub, alice, share_type, 0, true, 3_600_000);
    try position(&app.hub, alice, position_type, app.hub.events.items[1].value.object.get("event_id").?.string, "geo:-45.464212,-109.190012;u=20");
    try waitFor(t, "Live location: -45.464212, -109.190012");
    for (0..design.presets.len) |preset| for ([_]f32{ 1440, 1040, 700, 375 }) |width| {
        app.state.gallery.preset = preset;
        t.resize(width, 720);
        ws.show_room = true;
        app.frame();
        for ([_]Text{ "Live location: -45.464212, -109.190012", "Copy coordinates", "Open in map", "Update position", "Stop sharing", "Create poll" }) |label| {
            const rect = (find(t, label) orelse return error.Missing).rect;
            try expect(rect.w > 0 and rect.x >= 0 and rect.x + rect.w <= width);
        }
        ws.locations.create(&t.ctx, plain, "1, 2");
        ws.locations.what = 2;
        app.frame();
        for ([_]Text{ "Close (Escape)", "A place", "My live position", "8 hours", "Cancel", "Start sharing" }) |label| {
            const rect = (find(t, label) orelse return error.Missing).rect;
            try expect(rect.x >= 0 and rect.x + rect.w <= width and rect.y + rect.h <= 720);
        }
        try press(t, "Cancel");
        try expect(ws.locations.open == null);
    };
}

test "a place and a live position go to an encrypted room only as ciphertext" {
    if (!Inbox.Crypto.enabled) return error.SkipZigTest;
    var hub: TestHomeserver = undefined;
    try encryption.startHub(&hub);
    defer hub.deinit();
    hub.state_in_timeline = true;
    hub.state_ts = now();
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

    try waitFor(t, "Share location");
    try press(t, "Share location");
    ws.locations.point.set("12.345678, 87.654321");
    ws.locations.description.set("Hidden harbour");
    a.frame();
    try press(t, "Share");
    try waitFor(t, "Marked place: 12.345678, 87.654321");
    try press(t, "Share location");
    ws.locations.point.set("23.456789, 76.543219");
    ws.locations.what = 2;
    a.frame();
    try press(t, "Start sharing");
    try waitFor(t, "Live location: 23.456789, 76.543219");
    try expectEqual(1, hub.count("/state/" ++ share_type));
    try expectEqual(2, hub.count("/send/m.room.encrypted/"));
    for ([_]Text{ "12.345678", "87.654321", "23.456789", "76.543219", "Hidden", "geo:", "m.location", "msc3488.location" }) |secret| try hub.expectNeverReceived(secret);
    try expect(!try @import("client/tests.zig").dirContains(a.tmp.dir, "Hidden harbour"));
}
