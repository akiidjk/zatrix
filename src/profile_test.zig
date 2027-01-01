//! The pictures of users and the own profile, in the window against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("moderation_test.zig").App;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room = "!room:matrix.test";
const thumbnails = "/media/thumbnail/";

fn png(shade: u8) ![]u8 {
    var pixels: [96 * 96 * 4]u8 = @splat(shade);
    return ui.png.encode(gpa, .{ .bytes = &pixels, .width = 96, .height = 96 });
}

/// How often a picture is drawn, from its pixels and never from the file, which could move.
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

/// Until the room knows `user`, whether or not a row in view shows them.
fn waitMember(app: *App, user: Text) !void {
    for (0..4000) |_| {
        app.frame();
        for (app.state.workspace.worker.rooms.items) |item| if (std.mem.eql(u8, item.id, room)) for (item.members) |member| {
            if (std.mem.eql(u8, member.user_id, user)) return;
        };
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.MemberTimeout;
}

fn waitRequests(app: *App, part: Text, wanted: usize) !void {
    for (0..4000) |_| {
        app.frame();
        if (app.hub.count(part) == wanted) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.RequestTimeout;
}

fn setPicture(app: *App, user: Text, url: Text) !void {
    const content = try std.fmt.allocPrint(gpa, "{{\"membership\":\"join\",\"avatar_url\":\"{s}\"}}", .{url});
    defer gpa.free(content);
    try app.hub.setState(room, "m.room.member", user, user, content);
}

test "the picture of a user shows wherever the user does, and loads once" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const bytes = try png(200);
    defer gpa.free(bytes);
    try setPicture(&app, bob, try app.hub.addMedia(bytes));
    // Beside the message and in the member list.
    try waitDrawn(&app, bytes, 2);
    app.state.workspace.moderation.open(&app.tester.ctx, bob);
    try waitDrawn(&app, bytes, 3);
    try std.testing.expectEqual(1, app.hub.count(thumbnails));
    app.escape();

    // Somebody else's address that leads nowhere is asked for once, and leaves the initial.
    try setPicture(&app, bob, "mxc://elsewhere.test/gone");
    app.hub.fault = .{ .match = "elsewhere.test/gone", .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\"}" };
    try waitRequests(&app, "elsewhere.test/gone", 1);
    try setPicture(&app, bob, "no address");
    try waitDrawn(&app, bytes, 0);
    try std.testing.expectEqual(2, app.hub.count(thumbnails));
}

test "the moving picture of a user stands still" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const gif = @embedFile("testdata/moving.gif");
    try setPicture(&app, bob, try app.hub.addMedia(gif));
    try waitDrawn(&app, gif, 2);
    app.frame();
    try std.testing.expect(app.tester.ctx.gif_due == null);
    try std.testing.expectEqual(0, app.tester.text.images.anims.players.count());
}

test "the picture of a user shows in a format that NanoUI cannot read itself" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const avatars = &app.state.workspace.avatars;
    // A server without a smaller one answers with the file itself.
    const url = try app.hub.addMedia(@embedFile("testdata/picture.webp"));
    try setPicture(&app, bob, url);
    const key = try std.fmt.allocPrint(gpa, "avatar:{s}", .{url});
    defer gpa.free(key);
    for (0..2000) |_| {
        app.frame();
        if (avatars.cache.contains(key)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    // Empty is what a broken picture leaves.
    try std.testing.expect((avatars.cache.peek(key) orelse return error.PictureTimeout).len > 0);
}

test "pictures of users load only where pictures may load by themselves" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    app.state.workspace.customization.chat.auto_pictures = false;
    const bytes = try png(200);
    defer gpa.free(bytes);
    try setPicture(&app, bob, try app.hub.addMedia(bytes));
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"afterwards\"}");
    try app.waitText("afterwards");
    app.frame();
    app.frame();
    try std.testing.expectEqual(0, app.state.workspace.avatars.asked.count());
    // The same room would ask for it otherwise.
    app.state.workspace.customization.chat.auto_pictures = true;
    try waitDrawn(&app, bytes, 2);
}

test "a notification has the picture of who wrote" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    var fake: @import("notify.zig").Fake = .{};
    defer fake.deinit();
    app.state.workspace.notifications.adapter = fake.notify();
    app.state.workspace.settings.notification_mode = 2;
    const bytes = try png(200);
    defer gpa.free(bytes);
    try setPicture(&app, bob, try app.hub.addMedia(bytes));
    try waitDrawn(&app, bytes, 2);
    app.tester.ctx.input.window_active = false;
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"afterwards\"}");
    for (0..4000) |_| {
        app.tester.ctx.input.window_active = false;
        app.frame();
        if (fake.shown.items.len == 1 and !app.state.workspace.notifications.isBusy()) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expectEqualStrings("afterwards", fake.shown.items[0].body);
    try std.testing.expect(fake.shown.items[0].picture != null);
}

test "only pictures in view load, few at a time, and those lost with the connection load later" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const avatars = &app.state.workspace.avatars;
    const bytes = try png(200);
    defer gpa.free(bytes);
    const url = try app.hub.addMedia(bytes);
    for (0..80) |index| {
        // Each address is another picture, and leads to the same one.
        var user: [64]u8 = undefined;
        var address: [128]u8 = undefined;
        try setPicture(&app, try std.fmt.bufPrint(&user, "@user{d:0>2}:matrix.test", .{index}), if (index == 0) url else try std.fmt.bufPrint(&address, "mxc://matrix.test/gone{d}", .{index}));
    }
    app.hub.fault = .{ .match = "/gone", .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\"}", .count = 1000 };
    try waitMember(&app, "@user79:matrix.test");
    var idle: usize = 0;
    while (idle < 20) {
        app.frame();
        try std.testing.expect(avatars.loading.count() <= 2);
        idle = if (avatars.loading.count() == 0) idle + 1 else 0;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    const asked = app.hub.count(thumbnails);
    try std.testing.expect(asked > 5 and asked < 60);

    // Without a connection only the disk is asked, and then the server again.
    app.state.workspace.worker.offline = true;
    app.frame();
    try std.testing.expect(avatars.loading.count() > 2);
    try std.testing.expectEqual(asked, app.hub.count(thumbnails));
    app.state.workspace.worker.offline = false;
    for (0..4000) |_| {
        app.frame();
        if (app.hub.count(thumbnails) > asked) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
}

test "a picture that is much too large for its place is not kept" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const avatars = &app.state.workspace.avatars;
    const small = try png(1);
    defer gpa.free(small);
    const large = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(large);
    @memset(large, 0);
    @memcpy(large[0..small.len], small);
    const url = try app.hub.addMedia(large);
    try setPicture(&app, bob, url);
    const key = try std.fmt.allocPrint(gpa, "avatar:{s}", .{url});
    defer gpa.free(key);
    for (0..4000) |_| {
        app.frame();
        if (avatars.cache.contains(key)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    // Known as broken, so it is not asked for again.
    try std.testing.expectEqual(0, (avatars.cache.peek(key) orelse return error.PictureTimeout).len);
}

test "the own name and picture change in the settings and can be removed" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    workspace.settings.is_open = true;
    workspace.settings.tab = .account;
    try app.waitText("Save name");
    try waitRequests(&app, "GET /_matrix/client/v3/profile/", 1);
    try waitIdle(&app);

    workspace.profile.name.set("  Alice Ä ");
    app.frame();
    try app.click("Save name");
    try waitRequests(&app, "PUT /_matrix/client/v3/profile/%40alice%3Amatrix.test/displayname", 1);
    try waitRequests(&app, "GET /_matrix/client/v3/profile/", 2);
    try waitIdle(&app);
    try std.testing.expectEqualStrings("Alice Ä", workspace.profile.name.text());

    const bytes = try png(90);
    defer gpa.free(bytes);
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "me.png", .data = bytes });
    try dir.dir.writeFile(io, .{ .sub_path = "me.txt", .data = "no picture" });
    const root = try dir.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const text = try std.fs.path.join(gpa, &.{ root, "me.txt" });
    defer gpa.free(text);
    workspace.profile.setPicture(&workspace.worker, text);
    try app.waitText("This file cannot be read, or is no picture that can be used.");
    try std.testing.expectEqual(0, app.hub.count("/media/v3/upload"));

    const path = try std.fs.path.join(gpa, &.{ root, "me.png" });
    defer gpa.free(path);
    workspace.profile.setPicture(&workspace.worker, path);
    // A name that is not saved yet stays.
    workspace.profile.name.set("Alicia");
    try waitDrawn(&app, bytes, 1);
    try std.testing.expectEqualStrings("Alicia", workspace.profile.name.text());
    try std.testing.expectEqual(1, app.hub.count("/media/v3/upload"));
    try std.testing.expectEqual(1, app.hub.count("/avatar_url"));
    // The name of the file is nobody's business.
    try std.testing.expectEqual(0, app.hub.count("me.png"));

    // Undo brings nothing back for the next account.
    const field = workspace.profile.name.last_id;
    app.tester.ctx.focus = field;
    app.tester.typeText("x");
    try std.testing.expect(app.tester.ctx.edits.contains(field));

    try waitIdle(&app);
    try app.click("Remove picture");
    try waitDrawn(&app, bytes, 0);
    try std.testing.expectEqual(1, app.hub.count("DELETE "));
    try std.testing.expect(!app.tester.hasText("Remove picture"));
    workspace.resetSession(io, &app.tester.ctx);
    try std.testing.expect(!app.tester.ctx.edits.contains(field));
}

fn waitIdle(app: *App) !void {
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.profile.running == null) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.RequestTimeout;
}
