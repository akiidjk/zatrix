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
        const first = s.state().list.top().?;
        const before = topOf(&t, first).?;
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
