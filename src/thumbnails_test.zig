//! Headless tests of photos that the timeline shows from a smaller version, and the viewer as a whole.
const std = @import("std");
const ui = @import("nanoui").ui;
const Action = @import("client/Action.zig");
const ImageCache = @import("ui/ImageCache.zig");
const flows = @import("relations_test.zig");
const matrix = @import("matrix");
const App = flows.App;
const Text = []const u8;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const io = std.testing.io;
const gpa = std.testing.allocator;

const download = "/media/download/";
const thumbnail = "/media/thumbnail/";

/// A picture of one color, which tells versions apart.
fn png(app: *App, width: u32, height: u32, color: [4]u8) !Text {
    const a = app.hub.arena.allocator();
    const px = try a.alloc([4]u8, width * height);
    @memset(px, color);
    return ui.png.encode(a, .{ .bytes = std.mem.sliceAsBytes(px), .width = width, .height = height });
}

// In the order of `ui.png.encode` and of decoded pixels: blue, green, red.
const red: [4]u8 = .{ 0, 0, 255, 255 };
const blue: [4]u8 = .{ 255, 0, 0, 255 };

const Photo = struct { w: u32 = 1600, h: u32 = 1200, size: usize = 2_000_000, mimetype: Text = "image/png" };

fn send(app: *App, whole: Text, photo: Photo) !void {
    try app.hub.receiveMessage(flows.plain, flows.bob, try std.fmt.allocPrint(app.hub.arena.allocator(),
        \\{{"msgtype":"m.image","body":"photo","url":"{s}","info":{{"mimetype":"{s}","size":{d},"w":{d},"h":{d}}}}}
    , .{ try app.hub.addMedia(whole), photo.mimetype, photo.size, photo.w, photo.h }));
}

/// Where the picture with these colors is, in the viewer if that is open.
fn find(app: *App, color: [4]u8) ?ui.Rect {
    const in_viewer = app.state.workspace.picture_viewer.shown != null;
    for (app.tester.ctx.nodes.items) |node| if (node.content == .image and node.rect.w > 60) switch (node.content.image.source) {
        .pixels => |p| if (!in_viewer and std.mem.eql(u8, p.bgra[0..4], &color)) return node.rect,
        .encoded => |file| if (in_viewer) {
            const picture = ui.decodeImage(gpa, file, 8) catch continue;
            defer picture.deinit(gpa);
            if (std.mem.eql(u8, picture.bgra[0..4], &color)) return node.rect;
        },
        else => {},
    };
    return null;
}

fn waitPicture(app: *App, color: [4]u8) !ui.Rect {
    for (0..4000) |_| {
        app.frame();
        if (find(app, color)) |rect| return rect;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "the timeline shows a thumbnail, and the viewer and a saved file have the whole photo" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    app.tester.scale = 1;
    app.tester.text.setScale(1);
    const whole = try png(&app, 1600, 1200, red);
    app.hub.thumbnail = .{ .bytes = try png(&app, 400, 300, blue) };
    try send(&app, whole, .{});
    const shown = try waitPicture(&app, blue);
    try expectEqual(ui.Size{ .w = 400, .h = 300 }, ui.Size{ .w = shown.w, .h = shown.h });
    try expectEqual(1, app.hub.count("width=400&height=300&method=scale"));
    try expectEqual(0, app.hub.count(download));

    // The thumbnail fills the time until the whole one is there, at the same size.
    app.hub.hold_media.store(true, .release);
    app.tester.click(shown.x + 5, shown.y + 5);
    const early = try waitPicture(&app, blue);
    try expect(early.w > 800 and app.tester.hasText("Downloading…"));
    app.hub.hold_media.store(false, .release);
    try expectEqual(early, try waitPicture(&app, red));
    app.frame();
    try expect(!app.tester.hasText("Downloading…"));
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    _ = try waitPicture(&app, blue);

    // The second look costs nothing.
    app.tester.click(shown.x + 5, shown.y + 5);
    app.frame();
    try expect(find(&app, red) != null);
    try expectEqual(1, app.hub.count(download));

    const path = try std.fs.path.join(gpa, &.{ app.root, "saved.png" });
    defer gpa.free(path);
    _ = app.state.workspace.requestSaveMedia(app.state.workspace.picture_viewer.shown.?.source, path, "photo", true);
    try app.waitText("File saved");
    const saved = try app.tmp.dir.readFileAlloc(io, "saved.png", gpa, .unlimited);
    defer gpa.free(saved);
    try std.testing.expectEqualSlices(u8, whole, saved);
}

test "the viewer keeps the thumbnail if the whole photo does not come, and can try again" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    app.hub.thumbnail = .{ .bytes = try png(&app, 400, 300, blue) };
    try send(&app, try png(&app, 1600, 1200, red), .{});
    const shown = try waitPicture(&app, blue);
    app.hub.fault = .{ .match = download, .status = "404 Not Found" };
    app.tester.click(shown.x + 5, shown.y + 5);
    try app.waitText("Could not load the whole picture.");
    try expect(find(&app, blue) != null);
    try app.tester.clickText("Try again");
    _ = try waitPicture(&app, red);
}

test "a denser screen gets a larger thumbnail" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    app.hub.thumbnail = .{ .bytes = try png(&app, 800, 600, blue) };
    app.tester.scale = 2;
    app.tester.text.setScale(2);
    try send(&app, try png(&app, 1600, 1200, red), .{});
    const shown = try waitPicture(&app, blue);
    try expectEqual(400, shown.w);
    try expectEqual(1, app.hub.count("width=800&height=600"));
}

test "without a thumbnail that can be used the photo itself comes" {
    const Answer = enum { refused, missing, not_a_picture, damaged, tiny };
    for (std.enums.values(Answer)) |answer| {
        var app: App = undefined;
        try app.start(1040);
        defer app.deinit();
        const good = try png(&app, 400, 300, blue);
        switch (answer) {
            .refused => app.hub.fault = .{ .match = thumbnail, .status = "400 Bad Request", .body = "{\"errcode\":\"M_UNKNOWN\",\"error\":\"synthetic\"}" },
            .missing => app.hub.fault = .{ .match = thumbnail, .status = "404 Not Found", .body = "not json" },
            .not_a_picture => app.hub.thumbnail = .{ .bytes = "<html>", .content_type = "text/html" },
            .damaged => app.hub.thumbnail = .{ .bytes = good[0..60] },
            .tiny => app.hub.thumbnail = .{ .bytes = try png(&app, 40, 30, blue) },
        }
        try send(&app, try png(&app, 1600, 1200, red), .{});
        const shown = try waitPicture(&app, red);
        try expectEqual(400, shown.w);
        try expectEqual(1, app.hub.count(thumbnail));
        try expectEqual(1, app.hub.count(download));
        try expectEqual(null, app.state.workspace.action_notice);
    }
}

test "a file that was cut off has no end" {
    for ([_]Text{ "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR........IEND\xae\x42\x60\x82", "\xff\xd8\xff..\xff\xd9", "GIF89a..;" }) |whole| {
        try expect(ImageCache.hasEnd(whole));
        try expect(!ImageCache.hasEnd(whole[0 .. whole.len - 1]));
    }
    try expect(!ImageCache.hasEnd("<html>"));
}

test "a GIF and a small file are not worth or fit for a thumbnail" {
    for ([_]Photo{ .{ .mimetype = "image/gif" }, .{ .size = 5000 }, .{ .w = 400, .h = 300 } }) |photo| {
        var app: App = undefined;
        try app.start(1040);
        defer app.deinit();
        app.hub.thumbnail = .{ .bytes = try png(&app, 400, 300, blue) };
        try send(&app, try png(&app, 1600, 1200, red), photo);
        _ = try waitPicture(&app, red);
        try expectEqual(0, app.hub.count(thumbnail));
    }
}

/// Uploads the encrypted file and returns how an event names it.
fn encrypted(app: *App, bytes: Text) !matrix.encrypted_media.EncryptedFile {
    const a = app.hub.arena.allocator();
    const done = try matrix.encrypted_media.encryptAlloc(a, io, bytes);
    return .{ .url = try a.dupe(u8, try app.hub.addMedia(done.ciphertext)), .key = done.material.key, .iv = done.material.iv, .sha256 = done.material.sha256 };
}

test "an encrypted photo shows the encrypted thumbnail of its event, and itself if that is damaged" {
    for ([_]bool{ false, true }) |is_damaged| {
        var app: App = undefined;
        try app.start(1040);
        defer app.deinit();
        const whole = try encrypted(&app, try png(&app, 1600, 1200, red));
        var small = try encrypted(&app, try png(&app, 400, 300, blue));
        if (is_damaged) small.sha256[0] ^= 1;
        try app.hub.receiveMessage(flows.plain, flows.bob, try matrix.media_events.toJsonAlloc(app.hub.arena.allocator(), .{
            .msgtype = .image,
            .body = "photo",
            .source = .{ .encrypted = whole },
            .info = .{ .mimetype = "image/png", .size = 2_000_000, .w = 1600, .h = 1200, .thumbnail_source = .{ .encrypted = small } },
        }));
        const shown = try waitPicture(&app, if (is_damaged) red else blue);
        try expectEqual(400, shown.w);
        try expectEqual(@as(usize, if (is_damaged) 2 else 1), app.hub.count(download));
        // The server is never asked to scale what it cannot read.
        try expectEqual(0, app.hub.count(thumbnail));
        app.tester.click(shown.x + 5, shown.y + 5);
        _ = try waitPicture(&app, red);
    }
}

test "an encrypted photo has a preview only from its own encrypted thumbnail" {
    var cache: ImageCache = .{};
    defer cache.deinit();
    var urls = [_][16]u8{ "mxc://test/whole".*, "mxc://test/small".* };
    const file: matrix.encrypted_media.EncryptedFile = .{ .url = &urls[0], .key = @splat(1), .iv = @splat(0), .sha256 = @splat(2) };
    var small = file;
    small.url = &urls[1];
    var content: matrix.media_events.MediaContent = .{ .msgtype = .image, .body = "p.jpg", .source = .{ .encrypted = file }, .info = .{ .size = 2_000_000 } };
    var buffers: [2][512]u8 = undefined;
    const box: ui.Size = .{ .w = 400, .h = 300 };
    try expectEqual(null, cache.preview(&buffers[0], content, box, 1).?.smaller);
    content.info.?.thumbnail_source = .{ .plain = try .parse("mxc://test/small") };
    try expectEqual(null, cache.preview(&buffers[0], content, box, 1).?.smaller);
    content.info.?.thumbnail_source = .{ .encrypted = small };
    const first = cache.preview(&buffers[0], content, box, 1).?;
    try std.testing.expectEqualStrings("mxc://test/small", first.smaller.?.file.?.url);
    // Another message with the same photo cannot replace what this one shows.
    small.sha256 = @splat(4);
    content.info.?.thumbnail_source = .{ .encrypted = small };
    try expect(!std.mem.eql(u8, first.key, cache.preview(&buffers[1], content, box, 1).?.key));
}
