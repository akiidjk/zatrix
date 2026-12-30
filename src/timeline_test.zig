//! The timeline with more messages than anyone reads at once: only those around the view are built, and
//! the one being read stays where it is whatever happens to the others.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Workspace = @import("Workspace.zig");
const Inbox = @import("Inbox.zig");
const io = std.testing.io;
const gpa = std.testing.allocator;
const Text = []const u8;

const room = "!long:test";
const sentence = "Some words of a message that wraps over one line or over many, as the width of the window has it. ";
const words = sentence ++ sentence ++ sentence ++ sentence ++ sentence ++ sentence ++ sentence ++ sentence;
const picture_uri = "mxc://test/late";

const Scene = struct {
    ws: Workspace = .{},
    arena: std.heap.ArenaAllocator = .init(gpa),
    all: []Inbox.Message = &.{},
    from: usize = 0,
    to: usize = 0,

    fn init(self: *Scene, count: usize) !void {
        self.* = .{};
        const a = self.arena.allocator();
        self.all = try a.alloc(Inbox.Message, count);
        for (self.all, 0..) |*m, i| m.* = .{
            .sender = if (i / 5 % 2 == 0) "@alice:test" else "@bob:test",
            // Its own first words, and between one and some ten lines.
            .body = try std.fmt.allocPrint(a, "m{d}. {s}", .{ i, words[0 .. i * 7919 % 700] }),
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 60_000,
            .position = @intCast(i + 1),
            .event_id = try std.fmt.allocPrint(a, "$e{d}", .{i}),
        };
        self.to = count;
    }

    fn deinit(self: *Scene) void {
        self.ws.deinit(io);
        self.arena.deinit();
    }

    fn view(self: *Scene, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull().bg(c.theme.background);
        defer root.end();
        self.ws.image_cache.poll();
        self.ws.viewTimeline(c, io, .{ .id = room, .title = "Long" }, self.all[self.from..self.to], false, "@me:test");
    }

    fn state(self: *Scene) *Workspace.RoomState {
        return self.ws.room_states.getPtr(room).?;
    }
};

fn topOf(t: *ui.Tester, i: usize) ?f32 {
    var buf: [16]u8 = undefined;
    const start = std.fmt.bufPrint(&buf, "m{d}. ", .{i}) catch unreachable;
    for (t.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.startsWith(u8, node.content.text.str, start)) return node.rect.y;
    }
    return null;
}

/// The message being read, and where it is.
const Reading = struct {
    message: usize,
    y: f32,

    fn find(t: *ui.Tester, s: *Scene) !Reading {
        for (s.from..s.to) |i| if (topOf(t, i)) |y| if (y > 100 and y < 500) return .{ .message = i, .y = y };
        return error.NothingInView;
    }

    fn expectStill(self: Reading, t: *ui.Tester) !void {
        try std.testing.expectApproxEqAbs(self.y, topOf(t, self.message) orelse return error.NotBuilt, 1);
    }
};

test "thousands of messages build a screenful, and the one being read stays through every change" {
    for ([_]usize{ 2_000, 5_000 }) |count| {
        var s: Scene = undefined;
        try s.init(count);
        defer s.deinit();
        s.from = 200;
        s.to = count - 10;
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
        defer t.deinit();
        t.settle(0.2);
        // The end is in view from the first frame.
        try std.testing.expect(topOf(&t, s.to - 1) != null and topOf(&t, s.from) == null);

        var most: usize = 0;
        for (0..60) |_| {
            t.scroll(300, 300, 400);
            most = @max(most, t.ctx.nodes.items.len);
        }
        const id = s.state().scroll_id;
        for (0..20) |step| {
            ui.setScrollOffset(&t.ctx, id, .y, ui.scrollMax(&t.ctx, id) * @as(f32, @floatFromInt(step)) / 21);
            t.frame();
            most = @max(most, t.ctx.nodes.items.len);
        }
        // Some 20 boxes a message, however many there are.
        try std.testing.expect(most < 900);

        ui.setScrollOffset(&t.ctx, id, .y, ui.scrollMax(&t.ctx, id) / 2);
        t.settle(0.2);
        const reading: Reading = try .find(&t, &s);
        // New ones come.
        s.to = count;
        t.frame();
        try reading.expectStill(&t);
        try std.testing.expect(t.hasText("Jump to latest (10 new)"));
        // Older ones come, and take the header and the date from the first.
        s.from = 0;
        t.frame();
        try reading.expectStill(&t);
        // One over the view is edited, and one is deleted.
        const above = s.state().list.top().? - 1;
        s.all[above].body = words;
        t.frame();
        try reading.expectStill(&t);
        s.all[above].body = "short";
        t.frame();
        try reading.expectStill(&t);
        // A picture over the view arrives, larger than its place.
        s.all[above].media = .{ .msgtype = .image, .body = "late.png", .source = .{ .plain = try matrix.MxcUri.parse(picture_uri) } };
        t.frame();
        try reading.expectStill(&t);
        var pixels: [200 * 180 * 4]u8 = @splat(200);
        const png = try ui.png.encode(gpa, .{ .bytes = &pixels, .width = 200, .height = 180 });
        defer gpa.free(png);
        try std.testing.expect(s.ws.image_cache.put(picture_uri, png, "image/png"));
        t.frame();
        try reading.expectStill(&t);

        // Another width wraps every text anew. The first message in view is the one that stays.
        // With its text in view: of a row that shows only its lower edge, NanoUI holds the upper one.
        const first = s.state().list.top().?;
        ui.setScrollOffset(&t.ctx, id, .y, ui.scrollOffset(&t.ctx, id, .y) + topOf(&t, first).? - 6);
        t.settle(0.1);
        const before = topOf(&t, first).?;
        try std.testing.expect(before >= 0);
        for ([_]f32{ 1000, 500, 700 }) |width| {
            t.resize(width, 600);
            t.settle(0.1);
            try std.testing.expectApproxEqAbs(before, topOf(&t, first) orelse return error.NotBuilt, 1);
        }

        try t.clickText("Jump to latest (10 new)");
        t.settle(0.2);
        try std.testing.expect(topOf(&t, count - 1) != null and !t.hasText("New messages"));
        try std.testing.expect(s.state().list.following());
    }
}

test "a jump to a message that was never drawn shows it near the top" {
    var s: Scene = undefined;
    try s.init(3_000);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
    defer t.deinit();
    t.settle(0.2);
    s.ws.search.startJump(room, "$e700");
    t.ctx.changed = true;
    t.frame();
    try std.testing.expect(!s.ws.search.isJumping());
    const y = topOf(&t, 700) orelse return error.NotBuilt;
    // The row starts at 60, and a header or a date stands over the text.
    try std.testing.expect(y >= 60 and y < 160);
}

test "a selection comes back with its message, and is not copied while that is out of view" {
    var s: Scene = undefined;
    try s.init(2_000);
    defer s.deinit();
    s.all[1_999].body = "m1999. alpine parrot";
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
    defer t.deinit();
    t.settle(0.2);
    const last = t.findText("m1999. alpine parrot").?;
    t.doubleClick(last.x + last.w - 5, last.y + 5);
    try std.testing.expectEqualStrings("parrot", t.ctx.selection.text.items);
    t.scroll(300, 300, 5_000);
    try std.testing.expect(topOf(&t, 1_999) == null);
    try std.testing.expectEqualStrings("", t.ctx.selection.text.items);
    t.scroll(300, 300, -6_000);
    t.settle(0.1);
    try std.testing.expectEqualStrings("parrot", t.ctx.selection.text.items);

    // A session can end without a click, which would clear the selection too.
    const selected = t.ctx.selection.text.items;
    s.ws.resetSession(io, &t.ctx);
    try std.testing.expect(t.ctx.selection.anchor == null and t.ctx.selection.text.items.len == 0);
    try std.testing.expect(std.mem.allEqual(u8, selected, 0));
}

test "a drag over several messages selects them, also those that scroll out of view but are still built" {
    var s: Scene = undefined;
    try s.init(2_000);
    defer s.deinit();
    for (s.all[1_990..], 0..) |*m, i| m.body = ([_]Text{ "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten" })[i];
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
    defer t.deinit();
    t.settle(0.2);
    const from = t.findText("eight").?;
    const to = t.findText("ten").?;
    t.drag(from.x, from.y + 3, to.x + to.w + 2, to.y + 3);
    const all = try gpa.dupe(u8, t.ctx.selection.text.items);
    defer gpa.free(all);
    for ([_]Text{ "eight", "nine", "ten" }) |word| try std.testing.expect(std.mem.find(u8, all, word) != null);
}

test "leaving the session frees the timeline and forgets where it was" {
    var s: Scene = undefined;
    try s.init(300);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
    defer t.deinit();
    t.settle(0.2);
    t.scroll(300, 300, 500);
    const id = s.state().scroll_id;
    try std.testing.expect(t.ctx.scroll.contains(id));
    s.ws.resetSession(io, &t.ctx);
    try std.testing.expect(!t.ctx.scroll.contains(id) and t.ctx.retain.lists.items.len == 0);
    try std.testing.expectEqual(0, s.ws.room_states.count());
}

test "a GIF moves only while it is seen, and nothing of it is left after the session" {
    var s: Scene = undefined;
    try s.init(300);
    defer s.deinit();
    s.all[299].body = "m299. moving";
    s.all[299].media = .{ .msgtype = .image, .body = "moving.gif", .source = .{ .plain = try matrix.MxcUri.parse(picture_uri) } };
    try std.testing.expect(s.ws.image_cache.put(picture_uri, @embedFile("testdata/moving.gif"), "image/gif"));
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
    defer t.deinit();
    // The test sets the clock.
    t.dt = 0;
    t.time = 1;
    t.settle(0.1);
    const images = &t.text.images;
    const steps = images.anims.steps;
    try std.testing.expect(steps > 0 and t.ctx.gif_due != null);
    t.time += 0.11;
    t.frame();
    try std.testing.expect(images.anims.steps > steps);
    // A hidden window does not wake for it.
    try std.testing.expect(t.ctx.frame_in != null and t.ctx.frame_in_hidden == null);

    // Out of view it stands still, first while its row is still built and then without it.
    for ([_]f32{ 700, 5_000 }) |by| {
        t.scroll(300, 300, by);
        t.frame();
        try std.testing.expect(t.ctx.gif_due == null);
        const stopped = images.anims.steps;
        t.time += 1;
        t.frame();
        try std.testing.expectEqual(stopped, images.anims.steps);
    }
    try t.clickText("Jump to latest");
    t.frame();
    t.frame();
    try std.testing.expect(t.ctx.gif_due != null);

    t.ctx.frame_in = null;
    s.ws.resetSession(io, &t.ctx);
    // The next frame wipes the copy that the GPU has.
    try std.testing.expectEqual(0, t.ctx.frame_in);
    try std.testing.expectEqual(0, s.ws.image_cache.entries.count());
    try std.testing.expectEqual(0, images.anims.players.count());
    try std.testing.expectEqual(0, images.decoded.count());
    try std.testing.expect(std.mem.allEqual(u8, images.pixels, 0));
}

/// Gives message `i` a picture of its own, which is in the cache already.
fn givePicture(s: *Scene, i: usize, bytes: Text) !void {
    const uri = try std.fmt.allocPrint(s.arena.allocator(), "mxc://test/p{d}", .{i});
    s.all[i].media = .{ .msgtype = .image, .body = "photo.png", .source = .{ .plain = try matrix.MxcUri.parse(uri) } };
    try std.testing.expect(s.ws.image_cache.put(uri, bytes, null));
}

fn testPng(width: u32, height: u32) ![]u8 {
    const px = try gpa.alloc(u8, width * height * 4);
    defer gpa.free(px);
    for (px, 0..) |*byte, i| byte.* = if (i % 4 == 3) 255 else @truncate(i / 4 *% 7919 >> 5);
    return ui.png.encode(gpa, .{ .bytes = px, .width = width, .height = height });
}

/// The longest side of the pixels of the only picture on the screen, or 0 without one. An encoded
/// picture would be decoded while NanoUI paints, so there must be none.
fn shownSide(t: *ui.Tester) !u32 {
    var side: u32 = 0;
    // Icons are images too.
    for (t.ctx.nodes.items) |node| if (node.content == .image and node.rect.w > 60) switch (node.content.image.source) {
        .pixels => |p| side = @max(p.width, p.height),
        else => return error.DecodedByTheInterface,
    };
    return side;
}

fn waitPicture(t: *ui.Tester, side: u32) !void {
    for (0..4000) |_| {
        t.frame();
        if (try shownSide(t) == side) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "a photo is never decoded by the interface, and is as sharp as the screen" {
    var s: Scene = undefined;
    try s.init(300);
    defer s.deinit();
    s.all[299].body = "m299. photo";
    const png = try testPng(1500, 900);
    defer gpa.free(png);
    try givePicture(&s, 299, png);
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600, .scale = 1 });
    defer t.deinit();
    try waitPicture(&t, 400);

    // On a denser screen it is made anew, and until then the old one stays.
    t.scale = 2;
    t.text.setScale(2);
    t.frame();
    try std.testing.expectEqual(400, try shownSide(&t));
    try waitPicture(&t, 800);
    t.scale = 1;
    t.text.setScale(1);
    t.settle(0.1);
    try std.testing.expectEqual(800, try shownSide(&t));
    try std.testing.expect(s.ws.image_cache.decoding == null);
}

test "a photo that is damaged after its header says so" {
    var s: Scene = undefined;
    try s.init(300);
    defer s.deinit();
    const png = try testPng(600, 400);
    defer gpa.free(png);
    try givePicture(&s, 299, png[0..60]);
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
    defer t.deinit();
    for (0..4000) |_| {
        t.frame();
        if (t.hasText("Cannot show this picture. Save it to open it elsewhere.")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    t.settle(0.1);
    try std.testing.expect(s.ws.image_cache.decoding == null);
}

/// Runs until every picture on the screen is decoded.
fn settlePictures(t: *ui.Tester, s: *Scene) !void {
    for (0..4000) |_| {
        t.settle(0.1);
        if (s.ws.image_cache.decoding == null) return;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.Timeout;
}

test "only photos on the screen are decoded, and those stay whatever they need" {
    for ([_]usize{ @import("ui/ImageCache.zig").max_pixel_bytes, 1 }) |cap| {
        var s: Scene = undefined;
        try s.init(60);
        defer s.deinit();
        const cache = &s.ws.image_cache;
        cache.cap_pixel_bytes = cap;
        // All the files stay.
        cache.cap_bytes = 1 << 30;
        const png = try testPng(800, 600);
        defer gpa.free(png);
        for (0..60) |i| try givePicture(&s, i, png);
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 900, .scale = 1 });
        defer t.deinit();
        try settlePictures(&t, &s);
        const at_end = cache.pixel_bytes / (400 * 300 * 4);
        try std.testing.expect(at_end >= 2 and at_end <= 4);

        const id = s.state().scroll_id;
        for (0..30) |step| {
            ui.setScrollOffset(&t.ctx, id, .y, ui.scrollMax(&t.ctx, id) * @as(f32, @floatFromInt(29 - step)) / 30);
            t.frame();
        }
        try settlePictures(&t, &s);
        _ = try shownSide(&t);
        var shown: usize = 0;
        for (t.ctx.nodes.items) |node| {
            if (node.content == .image and node.rect.w > 60 and node.rect.y < 900 and node.rect.y + node.rect.h > 0) shown += 1;
        }
        try std.testing.expect(shown >= 2);
        // Not the many that went by, but for the few that a decoder had begun.
        const kept = cache.pixel_bytes / (400 * 300 * 4);
        try std.testing.expect(kept >= shown and kept < 30);
        if (cap == 1) try std.testing.expect(kept <= 5);
        // It does not go on forever where the limit is too low for the screen.
        for (0..10) |_| {
            t.settle(0.1);
            try std.testing.expect(cache.decoding == null);
        }
    }
}

test "a session that ends while a photo is decoded leaves nothing of it" {
    var s: Scene = undefined;
    try s.init(300);
    defer s.deinit();
    const png = try testPng(1500, 900);
    defer gpa.free(png);
    try givePicture(&s, 299, png);
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 700, .height = 600 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(s.ws.image_cache.decoding != null);
    // The cache may also forget the photo alone.
    s.ws.image_cache.cap_entries = 0;
    s.ws.image_cache.putBroken("other");
    try settlePictures(&t, &s);
    try std.testing.expectEqual(0, s.ws.image_cache.pixel_bytes);

    s.ws.image_cache.cap_entries = 64;
    try givePicture(&s, 299, png);
    t.frame();
    try std.testing.expect(s.ws.image_cache.decoding != null);
    s.ws.resetSession(io, &t.ctx);
    try std.testing.expect(s.ws.image_cache.decoding == null);
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    t.settle(0.1);
    try std.testing.expectEqual(0, s.ws.image_cache.entries.count());
    try std.testing.expectEqual(0, s.ws.image_cache.pixel_bytes);
}
