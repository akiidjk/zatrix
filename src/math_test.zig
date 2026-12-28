//! Pictures of formulas in messages: when they are drawn, kept and forgotten. A drawer of the test
//! stands for the library, except for the last test, which needs `-Dmath=true`.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Markdown = @import("client/Markdown.zig");
const MathRender = @import("client/MathRender.zig");
const MathCache = @import("ui/MathCache.zig");
const MessageText = @import("ui/MessageText.zig");
const relations = @import("relations_test.zig");
const polls = @import("polls_test.zig");
const App = relations.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

/// Draws a box in the color of the text, ten points wide for each byte. Refuses "bad".
const Fake = struct {
    var drawn: std.atomic.Value(usize) = .init(0);
    /// While set, the thread waits.
    var is_held: std.atomic.Value(bool) = .init(false);
    /// Calls that run. Nobody else waits for the threads of `MathCache`.
    var active: std.atomic.Value(usize) = .init(0);

    fn draw(gpa: std.mem.Allocator, request: MathRender.Request) MathRender.Error!MathRender.Picture {
        _ = active.fetchAdd(1, .acq_rel);
        defer _ = active.fetchSub(1, .acq_rel);
        while (is_held.load(.acquire)) std.Thread.yield() catch {};
        _ = drawn.fetchAdd(1, .monotonic);
        if (std.mem.eql(u8, request.tex, "bad")) return error.Unsupported;
        const width: u32 = @intFromFloat(@as(f32, @floatFromInt(request.tex.len * 10)) * request.scale);
        const height: u32 = @intFromFloat((if (request.display) request.size * 3 else request.size * 2) * request.scale);
        const pixels = try gpa.alloc(u32, width * height);
        const alpha: u32 = request.color & 0xff;
        @memset(pixels, std.mem.nativeToLittle(u32, alpha << 24 | request.color >> 8));
        return .{ .bgra = std.mem.sliceAsBytes(pixels), .width = width, .height = height, .baseline = @floatFromInt(height / 2) };
    }

    fn reset() void {
        finish();
        drawn.store(0, .monotonic);
    }

    /// Lets go of the threads and waits until they have drawn.
    fn finish() void {
        is_held.store(false, .release);
        while (active.load(.acquire) > 0) std.Thread.yield() catch {};
    }
};

const Scene = struct {
    math: MathCache = .{ .draw = &Fake.draw },
    preset: usize = 0,
    blocks: []const Markdown.Block = &.{},
    body: Text = "",
    tester: ui.Tester = undefined,

    fn start(self: *Scene, width: f32, height: f32) !void {
        Fake.reset();
        try self.tester.init(std.testing.allocator, ui.View.init(self, view), .{ .width = width, .height = height });
    }

    fn deinit(self: *Scene) void {
        Fake.is_held.store(false, .release);
        self.tester.deinit();
        self.math.deinit();
        Fake.finish();
    }

    fn view(self: *Scene, c: *ui.Context) void {
        var sys = design.presets[self.preset];
        sys.math = &self.math;
        c.theme = sys.theme;
        self.math.update(c, .{ sys.theme.text, sys.tokens.on_surface_variant });
        MessageText.message(c, sys, .{ .body = self.body, .name = "", .msgtype = null, .literal = false, .rich = self.blocks }, .{ .size = 16 }, 4);
    }

    fn frame(self: *Scene) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.1);
    }

    fn waitPictures(self: *Scene, count: usize) !void {
        for (0..2000) |_| {
            self.frame();
            if (pictures(&self.tester).len == count and self.math.job == null and self.math.wanted.items.len == 0) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        std.debug.print("{d} pictures\n", .{pictures(&self.tester).len});
        return error.NoPictures;
    }
};

/// Where the pictures are.
fn pictures(t: *ui.Tester) []const ui.Rect {
    var out: std.ArrayList(ui.Rect) = .empty;
    for (t.ctx.nodes.items) |node| if (node.content == .image) out.append(t.ctx.alloc(), node.rect) catch @panic("OOM");
    return out.items;
}

fn inlineMath(text: Text, start: usize, end: usize, tex: Text) Markdown.Block {
    const runs = std.testing.allocator.dupe(Markdown.Run, &.{.{ .start = start, .end = end, .look = .{}, .object = .{ .math = tex } }}) catch @panic("OOM");
    return .{ .kind = .text, .text = text, .runs = runs };
}

test "a formula is text until its picture is there, and stays text if none can be drawn" {
    const line = inlineMath("so x² holds", 3, 6, "x^2");
    defer std.testing.allocator.free(line.runs);
    var scene: Scene = .{ .blocks = &.{ line, .{ .kind = .{ .math = "\\frac{a}{b}" }, .text = "a/b" }, .{ .kind = .{ .math = "bad" }, .text = "as text" } } };
    try scene.start(600, 400);
    defer scene.deinit();
    const t = &scene.tester;
    Fake.is_held.store(true, .release);
    for (0..5) |_| scene.frame();
    try expect(t.hasText("so x² holds") and t.hasText("a/b") and pictures(t).len == 0);

    Fake.is_held.store(false, .release);
    try scene.waitPictures(2);
    try expect(t.hasText("as text") and !t.hasText("a/b") and !t.hasText("so x² holds"));
    for (0..5) |_| scene.frame();
    try expectEqual(3, Fake.drawn.load(.monotonic));

    // Between the words, in the middle of its box, and with the source for a screen reader.
    const inside = polls.find(t, "Formula: x^2").?;
    try expectEqual(.image, inside.role);
    const places = pictures(t);
    try expectEqual(30, places[0].w);
    try expect(places[0].x >= inside.rect.x and places[0].x + 30 <= inside.rect.x + inside.rect.w and inside.rect.w < 40);
    // The line has room for all of it.
    try expect(places[0].y >= inside.rect.y - 1 and places[0].y + places[0].h <= inside.rect.y + inside.rect.h + 1);
    const box = polls.find(t, "Formula: \\frac{a}{b}").?.rect;
    try std.testing.expectApproxEqAbs(box.x + box.w / 2, places[1].x + places[1].w / 2, 1);

    // A selection has the source.
    const at = places[1];
    t.drag(at.x + 1, at.y + at.h / 2, at.x + at.w - 1, at.y + at.h / 2);
    scene.frame();
    try expectEqualStrings("\\frac{a}{b}", t.ctx.selection.text.items);
}

test "waiting for a picture does not draw frames without a pause" {
    const both = [_]Markdown.Block{ .{ .kind = .{ .math = "x" }, .text = "x" }, .{ .kind = .{ .math = "yy" }, .text = "y" } };
    var scene: Scene = .{ .blocks = both[0..1] };
    try scene.start(300, 300);
    defer scene.deinit();
    Fake.is_held.store(true, .release);
    for (0..20) |_| {
        if (scene.math.job != null) break;
        scene.frame();
    }
    try expect(scene.math.job != null);
    for ([_][]const Markdown.Block{ both[0..1], &both }) |blocks| {
        scene.blocks = blocks;
        // A new one has to be seen first.
        for (0..3) |_| scene.frame();
        try expectEqual(blocks.len - 1, scene.math.wanted.items.len);
        try expect(scene.tester.ctx.frame_in.? > 0);
    }
    Fake.is_held.store(false, .release);
    try scene.waitPictures(2);
}

test "formulas grow with the zoom of the text" {
    const line = inlineMath("so x² holds", 3, 6, "x^2");
    defer std.testing.allocator.free(line.runs);
    var scene: Scene = .{ .blocks = &.{ line, .{ .kind = .{ .math = "y" }, .text = "y" } } };
    try scene.start(600, 400);
    defer scene.deinit();
    try scene.waitPictures(2);
    var before: [2]f32 = undefined;
    for (&before, pictures(&scene.tester)) |*h, place| h.* = place.h;
    scene.tester.ctx.setZoom(2);
    try scene.waitPictures(2);
    const line_rect = polls.find(&scene.tester, "Formula: x^2").?.rect;
    const after = pictures(&scene.tester);
    for (before, after) |h, place| try std.testing.expectApproxEqAbs(2 * h, place.h, 1);
    try expect(after[0].y >= line_rect.y - 1 and after[0].y + after[0].h <= line_rect.y + line_rect.h + 1);
}

test "a wide formula gets smaller on its own, and stays text in a line" {
    const words: [30][2]u8 = @splat("x+".*);
    const tex = std.mem.asBytes(&words);
    const line = inlineMath("so many", 3, 7, tex);
    defer std.testing.allocator.free(line.runs);
    var scene: Scene = .{ .blocks = &.{ line, .{ .kind = .{ .math = tex }, .text = "alone" } } };
    try scene.start(300, 400);
    defer scene.deinit();
    try scene.waitPictures(1);
    try expect(scene.tester.hasText("so many"));
    const at = pictures(&scene.tester)[0];
    try expect(at.x >= 0 and at.x + at.w <= 300 and at.w > 200);
    try std.testing.expectApproxEqAbs(600 / at.w, 16 * 1.2 * 3 / at.h, 0.2);
}

test "another theme draws formulas again, in its color, and the old pictures are gone" {
    var scene: Scene = .{ .blocks = &.{.{ .kind = .{ .math = "x" }, .text = "x" }} };
    try scene.start(300, 200);
    defer scene.deinit();
    var last: [4]u8 = undefined;
    for ([_]usize{ 0, 1 }) |preset| {
        scene.preset = preset;
        scene.frame();
        try scene.waitPictures(1);
        try expectEqual(1, scene.math.cache.entries.count());
        const text = design.presets[preset].theme.text;
        const pixel = scene.math.cache.entries.values()[0].bytes[0..4].*;
        for ([_]f32{ text.b, text.g, text.r, text.a }, pixel) |part, byte| try expectEqual(@as(u8, @intFromFloat(@round(part * 255))), byte);
        if (preset > 0) try expect(!std.mem.eql(u8, &last, &pixel));
        last = pixel;
    }
}

test "pictures have a limit, and what is out of view is not drawn" {
    const many: [40]u8 = @splat('x');
    var blocks: [40]Markdown.Block = undefined;
    for (&blocks, 0..) |*block, i| block.* = .{ .kind = .{ .math = many[0 .. i + 1] }, .text = "x" };
    var scene: Scene = .{ .blocks = &blocks };
    scene.math.cache.cap_entries = 6;
    try scene.start(500, 150);
    defer scene.deinit();
    for (0..2000) |_| {
        scene.frame();
        if (scene.math.job == null and scene.math.cache.entries.count() > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    const shown = Fake.drawn.load(.monotonic);
    try expect(shown > 0 and shown < 10);
    // One after another in view, they push the oldest out.
    for (1..12) |i| {
        scene.blocks = blocks[i..][0..1];
        try scene.waitPictures(1);
        try expect(scene.math.cache.entries.count() <= 6);
    }
}

test "signing out forgets formulas, also those that are being drawn" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    Fake.reset();
    const math = &app.state.workspace.math;
    math.draw = &Fake.draw;
    try app.hub.receiveMessage(relations.plain, relations.bob,
        \\{"msgtype":"m.text","body":"$$x^2$$","format":"org.matrix.custom.html","formatted_body":"<div data-mx-maths=\"x^2\">x^2</div>"}
    );
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (math.cache.entries.count() > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expectEqual(1, math.cache.entries.count());
    try expect(polls.find(&app.tester, "Formula: x^2") != null);

    Fake.is_held.store(true, .release);
    defer Fake.finish();
    try app.hub.receiveMessage(relations.plain, relations.bob,
        \\{"msgtype":"m.text","body":"$$y$$","format":"org.matrix.custom.html","formatted_body":"<div data-mx-maths=\"y\">y</div>"}
    );
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (math.job != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expect(math.job != null);
    // Does not wait for the thread.
    app.state.workspace.resetSession(io, &app.tester.ctx);
    try expect(math.job == null and math.cache.entries.count() == 0 and math.wanted.items.len == 0);
    try expect(math.draw != null);
}

test "the library draws the formulas of a message" {
    const native = MathRender.native orelse return error.SkipZigTest;
    const line = inlineMath("The roots are (−b ± √(b² − 4ac))/(2a) for any a.", 14, 14 + "(−b ± √(b² − 4ac))/(2a)".len, "\\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}");
    defer std.testing.allocator.free(line.runs);
    var scene: Scene = .{ .blocks = &.{
        line,
        .{ .kind = .{ .math = "\\int_0^\\infty e^{-x^2}\\,dx = \\frac{\\sqrt{\\pi}}{2}" }, .text = "integral" },
        .{ .kind = .{ .math = "A = \\begin{pmatrix} \\alpha & \\beta \\\\ \\gamma & \\delta \\end{pmatrix}" }, .text = "matrix" },
        .{ .kind = .{ .math = "\\nosuchmacro{x}" }, .text = "unknown" },
    } };
    scene.math.draw = native;
    try scene.start(500, 360);
    defer scene.deinit();
    try scene.waitPictures(3);
    try expect(scene.tester.hasText("unknown"));
}
