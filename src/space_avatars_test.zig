//! The pictures of Spaces and rooms, in the window against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const Echoes = @import("ui/Echoes.zig");
const App = @import("moderation_test.zig").App;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const space = "!space:matrix.test";
const nested = "!nested:matrix.test";
const thumbnails = "/media/thumbnail/";
const upload = "/media/v3/upload";
const put_avatar = "PUT /_matrix/client/v3/rooms/%21space%3Amatrix.test/state/m.room.avatar";

fn addSpace(app: *App, id: Text, name: Text, admin: Text) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = id, .encrypted = false, .members = &.{alice} });
    }
    var buffer: [128]u8 = undefined;
    try app.hub.setState(id, "m.room.create", "", admin, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(id, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(id, "m.room.power_levels", "", admin, try std.fmt.bufPrint(&buffer, "{{\"users\":{{\"{s}\":100}}}}", .{admin}));
    try app.hub.setState(id, "m.room.name", "", admin, try std.fmt.bufPrint(&buffer, "{{\"name\":\"{s}\"}}", .{name}));
    try app.waitText(name[0..1]);
}

fn setAvatar(app: *App, id: Text, url: Text) !void {
    var buffer: [256]u8 = undefined;
    try app.hub.setState(id, "m.room.avatar", "", alice, try std.fmt.bufPrint(&buffer, "{{\"url\":\"{s}\"}}", .{url}));
}

fn png(shade: u8) ![]u8 {
    var pixels: [96 * 96 * 4]u8 = @splat(shade);
    return ui.png.encode(gpa, .{ .bytes = &pixels, .width = 96, .height = 96 });
}

/// How often a picture is drawn, from its pixels.
fn drawn(app: *App, bytes: Text) usize {
    const wanted = ui.decodeImage(gpa, bytes, 96) catch return 0;
    defer wanted.deinit(gpa);
    var count: usize = 0;
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .image and node.content.image.source == .pixels and std.mem.eql(u8, node.content.image.source.pixels.bgra, wanted.bgra)) count += 1;
    }
    return count;
}

fn waitDrawn(app: *App, bytes: Text, wanted: usize) !void {
    for (0..4000) |_| {
        app.frame();
        if (drawn(app, bytes) == wanted) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("pictures: {d}, not {d}\n", .{ drawn(app, bytes), wanted });
    return error.PictureTimeout;
}

fn synced(app: *App, id: Text) ?Inbox.Space {
    for (app.state.workspace.worker.rooms.spaces) |s| if (std.mem.eql(u8, s.id, id)) return s;
    return null;
}

fn waitUrl(app: *App, url: ?Text) !void {
    for (0..4000) |_| {
        app.frame();
        if (synced(app, space)) |s| {
            if (url == null and s.avatar_url == null) return;
            if (url != null and s.avatar_url != null and std.mem.eql(u8, url.?, s.avatar_url.?)) return;
        }
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn lastBody(app: *App, part: Text) !Text {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    var index = app.hub.log.items.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.find(u8, app.hub.log.items[index], part) != null) return app.hub.bodies.items[index];
    }
    return error.NoRequest;
}

/// The settings of the Space, at the page with its picture.
fn openSettings(app: *App) !void {
    const ws = &app.state.workspace;
    if (ws.space_id) |id| gpa.free(id);
    ws.space_id = try gpa.dupe(u8, space);
    ws.main_view = .space_overview;
    app.frame();
    try app.clickLabel("Space settings");
    try app.waitText("Who can join");
}

test "the picture of a Space shows on the rail, at Home and on its page, in every theme and width" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try addSpace(&app, space, "Garden", alice);
    ws.main_view = .home;
    app.frame();
    try expect(t.hasText("G"));

    const bytes = try png(200);
    defer gpa.free(bytes);
    const url = try app.hub.addMedia(bytes);
    try setAvatar(&app, space, url);
    try waitUrl(&app, url);
    // The rail and the card at Home.
    try waitDrawn(&app, bytes, 2);
    try expect(!t.hasText("G"));

    // The rail, its name above the rooms, the header of its page and the row of another Space on that page.
    const child = try png(90);
    defer gpa.free(child);
    try addSpace(&app, nested, "Nested", alice);
    try setAvatar(&app, nested, try app.hub.addMedia(child));
    try app.hub.setState(space, "m.space.child", nested, alice, "{\"via\":[\"matrix.test\"]}");
    for (0..4000) |_| {
        app.frame();
        if (synced(&app, space).?.children.len == 1) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    ws.space_id = try gpa.dupe(u8, space);
    ws.main_view = .space_overview;
    try waitDrawn(&app, bytes, 3);
    try waitDrawn(&app, child, 1);

    for (0..design.presets.len) |preset| {
        app.state.gallery.preset = preset;
        app.frame();
        try expectEqual(3, drawn(&app, bytes));
    }
    // A narrow window has no rail.
    t.resize(600, 900);
    app.frame();
    try expectEqual(1, drawn(&app, bytes));
    ws.main_view = .home;
    app.frame();
    try expectEqual(1, drawn(&app, bytes));
    t.resize(1160, 1400);
    // One request for each picture, wherever it shows.
    try expectEqual(2, app.hub.count(thumbnails));

    // Only an address of a media repository counts.
    try setAvatar(&app, space, "https://elsewhere.test/track.png");
    try waitUrl(&app, null);
    app.frame();
    try expectEqual(0, drawn(&app, bytes));
    try expect(t.hasText("G"));
    try expectEqual(0, app.hub.count("elsewhere"));
}

test "the picture of a Space loads only where pictures may load by themselves, and is wiped on sign-out" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.customization.chat.auto_pictures = false;
    try addSpace(&app, space, "Garden", alice);
    const bytes = try png(200);
    defer gpa.free(bytes);
    const url = try app.hub.addMedia(bytes);
    try setAvatar(&app, space, url);
    try waitUrl(&app, url);
    app.frame();
    app.frame();
    try expectEqual(0, ws.avatars.asked.count());
    try expect(app.tester.hasText("G"));
    ws.customization.chat.auto_pictures = true;
    try waitDrawn(&app, bytes, 1);
    ws.resetSession(io, &app.tester.ctx);
    try expectEqual(0, ws.avatars.cache.entries.count());
}

test "a Space gets a picture, says why one cannot be set, and loses it again" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const moderation = &app.state.workspace.moderation;
    try addSpace(&app, space, "Garden", alice);
    try openSettings(&app);
    try app.waitText("Change picture…");
    try expect(!app.tester.hasText("Remove picture"));

    const bytes = try png(120);
    defer gpa.free(bytes);
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "garden.png", .data = bytes });
    try dir.dir.writeFile(io, .{ .sub_path = "garden.txt", .data = "no picture" });
    const root = try dir.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const text = try std.fs.path.join(gpa, &.{ root, "garden.txt" });
    defer gpa.free(text);
    const path = try std.fs.path.join(gpa, &.{ root, "garden.png" });
    defer gpa.free(path);

    moderation.setPicture(text);
    app.tester.ctx.changed = true;
    app.tester.settle(0);
    try app.waitText("This file cannot be read, or is no picture that can be used.");
    try expectEqual(0, app.hub.count(upload));
    try app.click("Dismiss");

    // Nothing is uploaded for a room that turns out to be encrypted, or does not say.
    app.hub.fault = .{ .match = "state/m.room.encryption", .status = "200 OK", .body = "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}" };
    moderation.setPicture(path);
    try app.waitText("Could not change the picture: the room is encrypted");
    try app.click("Dismiss");
    app.hub.fault = .{ .match = "state/m.room.encryption", .status = "500 Internal Server Error" };
    moderation.setPicture(path);
    try app.waitText("Could not change the picture: the server did not say if the room is encrypted");
    try app.click("Dismiss");
    try expectEqual(0, app.hub.count(upload));

    // The synced permissions can be out of date.
    app.hub.fault = .{ .match = put_avatar, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    moderation.setPicture(path);
    try expect(moderation.op != null and moderation.op.?.failure == null);
    try app.waitText("Could not change the picture: not allowed");
    try app.click("Retry");
    try app.waitText("Remove picture");
    // The rail, the name above the rooms, the page and the settings over it.
    try waitDrawn(&app, bytes, 4);
    try expectEqual(2, app.hub.count(put_avatar));
    const url = synced(&app, space).?.avatar_url.?;
    try expect(std.mem.startsWith(u8, url, "mxc://matrix.test/media"));
    var buffer: [128]u8 = undefined;
    try expectEqualStrings(try std.fmt.bufPrint(&buffer, "{{\"url\":\"{s}\"}}", .{url}), try lastBody(&app, put_avatar));
    // The name of the file is nobody's business.
    try expectEqual(0, app.hub.count("garden.png"));

    try app.click("Remove picture");
    try waitUrl(&app, null);
    try waitDrawn(&app, bytes, 0);
    try expectEqualStrings("{}", try lastBody(&app, put_avatar));
    try expect(app.tester.hasText("G") and !app.tester.hasText("Remove picture"));
}

test "without the permission a Space shows its picture and offers no change" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    try addSpace(&app, space, "Garden", bob);
    const bytes = try png(60);
    defer gpa.free(bytes);
    try setAvatar(&app, space, try app.hub.addMedia(bytes));
    try openSettings(&app);
    try waitDrawn(&app, bytes, 4);
    for ([_]Text{ "Change picture…", "Remove picture" }) |label| try expect(!app.tester.hasText(label));
}

test "a Space keeps its picture while a change of it is on its way" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var echoes: Echoes = .{};
    defer echoes.deinit();
    echoes.setTag(.{ .room_id = space, .tag = "m.favourite", .on = true }, 1);
    const shown = echoes.spaces(arena.allocator(), &.{.{ .id = space, .title = "Garden", .avatar_url = "mxc://matrix.test/a" }}, 0);
    try expect(shown[0].favourite);
    try expectEqualStrings("mxc://matrix.test/a", shown[0].avatar_url.?);
}

const room = "!room:matrix.test";
const other = "!other:matrix.test";
const admin_levels = "{\"users\":{\"" ++ alice ++ "\":100}}";

fn waitRoomUrl(app: *App, id: Text, wanted: bool) !void {
    for (0..4000) |_| {
        app.frame();
        for (app.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.id, id) and (r.avatar_url != null) == wanted) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

/// How many buttons a screen reader finds with that name, encrypted or not.
fn buttons(app: *App, title: Text, encrypted: bool) !usize {
    var elements: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&app.tester.ctx, app.tester.ctx.alloc(), &elements);
    var count: usize = 0;
    for (elements.items) |element| {
        if (element.role == .button and std.mem.find(u8, element.label, title) != null and std.mem.endsWith(u8, element.label, ", Encrypted") == encrypted) count += 1;
    }
    return count;
}

test "the picture of a room shows in the list, its header, at Home and in its Space, and an encrypted one keeps its lock" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    // The bar of recent rooms would show it once more.
    ws.settings.show_breadcrumbs = false;
    ws.side_panel_open = false;
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Zebra\"}");
    try app.hub.setState(room, "m.room.encryption", "", alice, "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}");
    try app.waitText("Zebra");
    try app.waitText("Z");
    const bytes = try png(150);
    defer gpa.free(bytes);
    ws.customization.chat.auto_pictures = false;
    const url = try app.hub.addMedia(bytes);
    try setAvatar(&app, room, url);
    try waitRoomUrl(&app, room, true);
    app.frame();
    app.frame();
    try expectEqual(0, ws.avatars.asked.count());
    try expect(t.hasText("Z"));
    ws.customization.chat.auto_pictures = true;

    // The list and the header.
    try waitDrawn(&app, bytes, 2);
    try expect(!t.hasText("Z"));
    try expectEqual(1, try buttons(&app, "Zebra", true));
    try expectEqual(0, try buttons(&app, "Zebra", false));
    for (0..design.presets.len) |preset| {
        app.state.gallery.preset = preset;
        app.frame();
        try expectEqual(2, drawn(&app, bytes));
    }

    // The list and the favourites at Home.
    ws.echoes.setTag(.{ .room_id = room, .tag = "m.favourite", .on = true }, 1 << 40);
    ws.main_view = .home;
    try waitDrawn(&app, bytes, 2);

    // The list and the row in its Space, and then the row at Home of the directory.
    try addSpace(&app, space, "Garden", alice);
    try app.hub.setState(space, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"]}");
    for (0..4000) |_| {
        app.frame();
        if (synced(&app, space).?.children.len == 1) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    ws.space_id = try gpa.dupe(u8, space);
    ws.main_view = .space_overview;
    try waitDrawn(&app, bytes, 2);
    gpa.free(ws.space_id.?);
    ws.space_id = null;
    try waitDrawn(&app, bytes, 2);
    try expectEqual(1, try buttons(&app, "Open Zebra", true));
    // A narrow window has only one of them.
    t.resize(375, 900);
    app.frame();
    try expectEqual(1, drawn(&app, bytes));
    ws.main_view = .timeline;
    ws.show_room = true;
    try waitDrawn(&app, bytes, 1);
    t.resize(1160, 1400);
    try expectEqual(1, app.hub.count(thumbnails));

    // Without an address, or with one that is none, there is no picture.
    for ([_]Text{ "{}", "{\"url\":\"\"}", "{\"url\":\"https://elsewhere.test/track.png\"}" }) |content| {
        try setAvatar(&app, room, url);
        try waitRoomUrl(&app, room, true);
        try app.hub.setState(room, "m.room.avatar", "", alice, content);
        try waitRoomUrl(&app, room, false);
    }
    try expect(t.hasText("Z"));
}

test "a room gets a picture and loses it again, and an encrypted one says why it gets none" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    const ws = &app.state.workspace;
    const bytes = try png(80);
    defer gpa.free(bytes);
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "room.png", .data = bytes });
    const root = try dir.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const path = try std.fs.path.join(gpa, &.{ root, "room.png" });
    defer gpa.free(path);

    // The bar of recent rooms would show it once more.
    ws.settings.show_breadcrumbs = false;
    ws.side_panel_open = false;
    ws.manage(room, .general);
    try app.waitText("Change picture…");
    try expect(app.tester.containsText("It is never encrypted.") and !app.tester.hasText("Remove picture"));
    ws.moderation.setPicture(path);
    try app.waitText("Remove picture");
    // The list, the header and the settings.
    try waitDrawn(&app, bytes, 3);
    try expect(std.mem.find(u8, try lastBody(&app, "%21room%3Amatrix.test/state/m.room.avatar"), "mxc://matrix.test/media") != null);
    try app.click("Remove picture");
    try waitRoomUrl(&app, room, false);
    try waitDrawn(&app, bytes, 0);

    try app.hub.setState(room, "m.room.encryption", "", alice, "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}");
    try app.waitText("This room is encrypted and its picture would not be, so Zatrix does not set one.");
    try expect(!app.tester.hasText("Change picture…"));
    try expectEqual(1, app.hub.count(upload));
}
