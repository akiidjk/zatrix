//! The cards of linked pages, in the window against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("moderation_test.zig").App;
const MessageText = @import("ui/MessageText.zig");
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room = "!room:matrix.test";
const asked = "/media/preview_url";

var opened: [128]u8 = undefined;
var opened_len: usize = 0;

fn remember(url: Text) bool {
    opened_len = @min(url.len, opened.len);
    @memcpy(opened[0..opened_len], url[0..opened_len]);
    return true;
}

fn idle(app: *App) !void {
    const previews = &app.state.workspace.link_previews;
    var quiet: usize = 0;
    for (0..4000) |_| {
        app.frame();
        quiet = if (previews.running == null) quiet + 1 else 0;
        if (quiet == 5) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.PreviewTimeout;
}

test "a link shows what the homeserver knows about the page, and opens the address of the message" {
    MessageText.open_url = remember;
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    var pixels: [320 * 160 * 4]u8 = @splat(120);
    const png = try ui.png.encode(gpa, .{ .bytes = &pixels, .width = 320, .height = 160 });
    defer gpa.free(png);
    const a = app.hub.arena.allocator();
    try app.hub.link_previews.put(a, "https://docs.example/a", try std.fmt.allocPrint(a, "{{\"og:site_name\":\"Docs\",\"og:title\":\"All about it\",\"og:description\":\"In short.\",\"og:url\":\"https://elsewhere.example\",\"og:image\":\"{s}\"}}", .{try app.hub.addMedia(png)}));
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"read https://docs.example/a#part and http://192.168.1.1/ and https://gone.example\"}");
    try app.waitText("All about it");
    for ([_]Text{ "Docs · docs.example", "In short." }) |text| try std.testing.expect(app.tester.hasText(text));
    try app.click("All about it");
    try std.testing.expectEqualStrings("https://docs.example/a#part", opened[0..opened_len]);

    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"again https://docs.example/a\"}");
    try app.waitText("again https://docs.example/a");
    try idle(&app);
    // Once for each page. The private address stays here.
    try std.testing.expectEqual(2, app.hub.count(asked));
    try std.testing.expectEqual(0, app.hub.count("192.168"));
    try std.testing.expectEqual(0, app.hub.count("part"));
    try std.testing.expectEqual(1, app.hub.count("/media/thumbnail/"));
    var pictures: usize = 0;
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .image and node.content.image.source == .pixels and node.content.image.source.pixels.width == 320) pictures += 1;
    }
    try std.testing.expectEqual(2, pictures);
}

test "no link of an encrypted room reaches the homeserver unless the user allows it" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const settings = &app.state.workspace.settings;
    try app.hub.link_previews.put(app.hub.arena.allocator(), "https://docs.example/a", "{\"og:title\":\"All about it\"}");
    try app.hub.setState(room, "m.room.encryption", "", alice, "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}");
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"private https://docs.example/a\"}");
    try app.waitText("private https://docs.example/a");
    try idle(&app);
    try std.testing.expectEqual(0, app.hub.count(asked));
    settings.encrypted_link_previews = true;
    settings.show_link_previews = false;
    try idle(&app);
    try std.testing.expectEqual(0, app.hub.count(asked));
    settings.show_link_previews = true;
    try app.waitText("All about it");
}
