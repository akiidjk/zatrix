//! Dragging in a room list that is longer than the window: what is marked as the place for the drop.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const room_list_test = @import("room_list_test.zig");
const Window = room_list_test.Window;
const Text = []const u8;
const gpa = std.heap.c_allocator;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

const Stage = struct {
    arena: std.heap.ArenaAllocator,
    rooms: []Inbox.Room,
    window: Window,

    fn start(self: *Stage, count: usize) !void {
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        self.rooms = try room_list_test.makeRooms(self.arena.allocator(), count);
        try self.window.start(700, self.rooms);
        // One of the filters is called like a section.
        self.window.ws.settings.list_filters = false;
        self.window.frame();
    }

    fn deinit(self: *Stage) void {
        self.window.tester.ctx.payload_drag = .{};
        self.window.deinit();
        self.arena.deinit();
    }

    fn view(self: *Stage) !ui.Rect {
        return (try self.window.list()).rect;
    }

    fn place(self: *Stage, text: Text) !ui.Rect {
        const found = self.window.tester.findText(text) orelse return error.NoText;
        return if (found.x < 330) found else error.NotInList;
    }

    /// Presses the row or heading, and moves far enough for a drag.
    fn grab(self: *Stage, text: Text) !void {
        const t = &self.window.tester;
        const at = try self.place(text);
        t.down(at.x + 4, at.y + 4);
        t.move(at.x + 4, at.y + 12);
        t.frame();
        try expect(ui.dragging(&t.ctx) != null);
    }

    /// The box over the place for a room. It has to be over the rows, which would hide it.
    fn glow(self: *Stage) ?ui.Rect {
        const c = &self.window.tester.ctx;
        var found: ?ui.Rect = null;
        for (c.nodes.items) |node| {
            const rect = node.rect;
            if (std.meta.eql(node.style.background, c.theme.accent.alpha(0.14))) {
                found = rect;
            } else if (found) |mark| {
                if (node.interactive and rect.x < 330 and rect.x > 60 and mark.contains(.{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 })) return null;
            }
        }
        return found;
    }

    fn expectGlow(self: *Stage, top: f32, bottom: f32) !void {
        const mark = self.glow() orelse return error.NoGlow;
        try expectApprox(top, mark.y, 0.6);
        try expectApprox(bottom, mark.y + mark.h, 0.6);
    }
};

test "the glow covers what is in view of a long section, in every frame while the list scrolls" {
    var stage: Stage = undefined;
    try stage.start(400);
    defer stage.deinit();
    const t = &stage.window.tester;
    stage.window.ws.settings.sections.toggle(.{ .kind = .direct });
    stage.window.frame();
    // A favourite, which goes back to the other rooms.
    try stage.grab("Room 00007");
    const list = try stage.view();
    const heading = try stage.place("Rooms");
    t.move(heading.x + 10, heading.y + 4);
    t.frame();
    var mark = stage.glow() orelse return error.NoGlow;
    try expect(mark.y > list.y and mark.y <= heading.y and heading.y - mark.y < 12);
    try expectApprox(list.y + list.h, mark.y + mark.h, 0.6);
    t.move(list.x + 40, list.y + list.h - 8);
    var top = mark.y;
    for (0..200) |_| {
        t.frame();
        mark = stage.glow() orelse return error.NoGlow;
        // Its upper end goes up with the heading, and stays at the edge of the list then.
        try expect(mark.y <= top and mark.y >= list.y - 0.1);
        // With the heading of this frame, not of the last one.
        if (mark.y > list.y + 1) for (t.ctx.nodes.items) |node| {
            if (node.rect.h == 30 and node.rect.x < 330 and @abs(node.rect.y - mark.y) < 0.6) break;
        } else return error.GlowIsLate;
        top = mark.y;
        try expectApprox(list.y + list.h, mark.y + mark.h, 0.6);
    }
    try stage.expectGlow(list.y, list.y + list.h);
}

test "the list stops at its end and keeps the glow there" {
    var stage: Stage = undefined;
    try stage.start(60);
    defer stage.deinit();
    const t = &stage.window.tester;
    for (stage.rooms) |*room| room.low_priority = false;
    stage.window.frame();
    try stage.grab("Room 00007");
    const list = try stage.view();
    t.move(list.x + 40, list.y + list.h - 8);
    for (0..700) |_| t.frame();
    const id = (try stage.window.list()).id;
    const max = t.ctx.scroll_max.get(id).?;
    try expectApprox(max, t.ctx.scroll.get(id).?, 0.6);
    // Low priority is the last one, and there only for the drag.
    const heading = try stage.place("Low priority");
    const mark = stage.glow() orelse return error.NoGlow;
    // The heading and the line that says that it is empty.
    try expect(mark.contains(.{ .x = heading.x, .y = heading.y + 2 }) and mark.h < 70);
    for (0..10) |_| {
        t.frame();
        try std.testing.expectEqual(mark, stage.glow() orelse return error.NoGlow);
    }
}

test "sections that are there for a drag only do not move the rows in view" {
    var stage: Stage = undefined;
    try stage.start(400);
    defer stage.deinit();
    const t = &stage.window.tester;
    for (stage.rooms) |*room| room.favourite = false;
    // Only in the whole list they are always there.
    stage.window.ws.room_filter = .rooms;
    // Under the pointer a row has more in it, and still needs room for the whole name in any font.
    stage.window.ws.settings.sidebars.list = 480;
    stage.window.frame();
    try stage.window.scrollTo(3000);
    stage.window.frame();
    const list = try stage.view();
    var name: [10]u8 = undefined;
    const before = for (0..400) |i| {
        const found = stage.place(try std.fmt.bufPrint(&name, "Room {d:0>5}", .{i})) catch continue;
        if (found.y > list.y + 200 and found.y < list.y + 300) break found;
    } else return error.NoRow;
    try stage.grab(&name);
    // Favourites came, above the view.
    try expect(stage.window.ws.drag_shift.? > 0);
    try expectApprox(before.y, (try stage.place(&name)).y, 0.6);
    t.key(.escape);
    t.up();
    stage.window.frame();
    try expectApprox(before.y, (try stage.place(&name)).y, 0.6);
}

test "a heading that is dragged shows a line where it would go" {
    var stage: Stage = undefined;
    try stage.start(30);
    defer stage.deinit();
    const t = &stage.window.tester;
    const sections = &stage.window.ws.settings.sections;
    for ([_]@import("ui/Sections.zig").Section{ .{ .kind = .direct }, .{ .kind = .rooms }, .{ .kind = .custom, .tag = "u.work" } }) |section| sections.toggle(section);
    stage.window.frame();
    const line = struct {
        fn at(s: *Stage) ?ui.Rect {
            const c = &s.window.tester.ctx;
            for (c.nodes.items) |node| if (node.rect.h == 2 and node.rect.w > 200 and std.meta.eql(node.style.background, @as(?ui.Color, c.theme.accent))) return node.rect;
            return null;
        }
    }.at;
    try stage.grab("Direct messages");
    try expect(line(&stage) == null);
    const rooms = try stage.place("Rooms");
    t.move(rooms.x + 10, rooms.y + 4);
    t.frame();
    // It goes behind that one, and in front of one that is above.
    try expect(stage.glow() == null and line(&stage).?.y > rooms.y + rooms.h);
    const top = try stage.place("Favourites");
    t.move(top.x + 10, top.y + 4);
    t.frame();
    try expect(line(&stage).?.y < top.y);
    t.up();
    stage.window.frame();
    try expect(line(&stage) == null);
    try expect((try stage.place("Direct messages")).y < (try stage.place("Favourites")).y);
}
