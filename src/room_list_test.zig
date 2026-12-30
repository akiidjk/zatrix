//! The room list and the quick switcher with more rooms than fit. A window that is high enough for all of
//! them builds every row, so it tells what a normal one has to show, and where.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const Workspace = @import("Workspace.zig");
const Text = []const u8;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Node = std.meta.Child(@FieldType(@FieldType(ui.Context, "nodes"), "items"));

pub const Window = struct {
    ws: Workspace = .{},
    session: matrix.auth.Session,
    preset: usize = 0,
    tester: ui.Tester,

    pub fn start(self: *Window, height: f32, rooms: []Inbox.Room) !void {
        self.* = .{
            .session = try .init(gpa, .{ .base_url = "https://example.org", .user_id = "@me:example.org", .access_token = "synthetic", .device_id = "DEVICE" }),
            .tester = undefined,
        };
        self.ws.worker.rooms.items = rooms;
        self.ws.worker.ready = true;
        self.ws.worker.loaded = true;
        self.ws.settings.send_read_receipts = false;
        self.ws.selected = try gpa.dupe(u8, rooms[3].id);
        var v: ui.View = .init(self, view);
        v.after_frame = afterFrame;
        try self.tester.init(std.testing.allocator, v, .{ .width = 1000, .height = height });
        self.frame();
    }

    pub fn deinit(self: *Window) void {
        self.tester.deinit();
        // The test owns them.
        self.ws.worker.rooms.items = &.{};
        self.ws.worker.rooms.spaces = &.{};
        self.ws.worker.rooms.invites = &.{};
        self.ws.deinit(io);
        self.session.deinit(gpa);
    }

    fn view(self: *Window, c: *ui.Context) void {
        self.ws.moderation.env = null;
        self.ws.avatars.room = null;
        const system = design.presets[0].withCustomization(self.ws.customization);
        system.apply(c);
        const root = ui.div(c).column().sizeFull();
        // After the end of it.
        defer if (system.rtl) @import("rtl.zig").mirror(c, root.index);
        defer root.end();
        _ = self.ws.view(c, system, io, "/nonexistent-room-list-test", &self.session, &self.preset);
    }

    fn afterFrame(ptr: *anyopaque, c: *ui.Context) void {
        const self: *Window = @ptrCast(@alignCast(ptr));
        self.ws.afterFrame(c);
        design.revealFocus(c);
    }

    pub fn frame(self: *Window) void {
        for (0..3) |_| self.tester.frame();
    }

    /// The box that scrolls: of the room list, of the members, or of the dialog over it.
    pub fn list(self: *Window) !*Node {
        var found: ?*Node = null;
        for (self.tester.ctx.nodes.items) |*node| {
            if (!node.style.scroll) continue;
            if (self.ws.quick_switcher_open) {
                if (node.style.max_height == 280) return node;
            } else if (self.ws.managed_id != null or self.ws.side_panel_open) {
                // The last one is the side panel, and the dialog is over it.
                found = node;
            } else {
                const side = if (self.ws.customization.rtl) 1000 - node.rect.x - node.rect.w else node.rect.x;
                if (side > 50 and side < 70 and node.rect.w > 200) found = node;
            }
        }
        return found orelse error.NoList;
    }

    /// From the top of what the list holds, wherever it is scrolled to.
    fn place(self: *Window, box: *const Node, rect: ui.Rect) ui.Rect {
        var at = rect;
        at.x -= box.rect.x;
        at.y += (self.tester.ctx.scroll.get(box.id) orelse 0) - box.rect.y;
        return at;
    }

    pub fn isIn(self: *Window, box: *const Node, index: usize) bool {
        var at: u32 = @intCast(index);
        while (at != 0) {
            at = self.tester.ctx.node(at).parent;
            if (self.tester.ctx.node(at) == box) return true;
        }
        return false;
    }

    pub fn scrollTo(self: *Window, offset: f32) !void {
        ui.setScrollOffset(&self.tester.ctx, (try self.list()).id, .y, offset);
        // One frame has to do.
        self.tester.frame();
    }

    fn focusText(self: *Window) Text {
        const c = &self.tester.ctx;
        for (c.nodes.items, 0..) |node, i| if (node.id == c.focus) return ui.access.textOf(c, c.alloc(), @intCast(i)) catch "";
        return "";
    }

    pub fn isFocusInView(self: *Window) !bool {
        const c = &self.tester.ctx;
        const box = (try self.list()).rect;
        const rect = c.rects.get(c.focus) orelse return false;
        return rect.y >= box.y and rect.y + rect.h <= box.y + box.h;
    }
};

/// Everything that `all` has in the view of `some` is there too, and nothing is in another place.
pub fn expectSame(all: *Window, some: *Window) !void {
    const whole = try all.list();
    const part = try some.list();
    const offset = some.tester.ctx.scroll.get(part.id) orelse 0;
    var places: std.AutoHashMapUnmanaged(u64, ui.Rect) = .empty;
    defer places.deinit(gpa);
    var end: f32 = 0;
    for (all.tester.ctx.nodes.items, 0..) |node, i| if (all.isIn(whole, i)) {
        const at = all.place(whole, node.rect);
        try places.put(gpa, node.id, at);
        end = @max(end, at.y + at.h);
    };
    // The bottom of the padding too.
    try std.testing.expectApproxEqAbs(@max(0, end + whole.style.padding.bottom - part.rect.h), some.tester.ctx.scroll_max.get(part.id) orelse 0, 0.6);
    var built: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer built.deinit(gpa);
    for (some.tester.ctx.nodes.items, 0..) |node, i| if (some.isIn(part, i)) {
        try built.put(gpa, node.id, {});
        // What stands for the rows that are left out is empty.
        const want = places.get(node.id) orelse {
            try expect(node.content == .none and node.first_child == std.math.maxInt(u32) and !node.interactive);
            const y = some.place(part, node.rect).y;
            try expect(y + node.rect.h <= offset or y >= offset + part.rect.h);
            continue;
        };
        const at = some.place(part, node.rect);
        try std.testing.expectApproxEqAbs(want.x, at.x, 0.6);
        try std.testing.expectApproxEqAbs(want.y, at.y, 0.6);
        try std.testing.expectApproxEqAbs(want.w, at.w, 0.6);
        try std.testing.expectApproxEqAbs(want.h, at.h, 0.6);
    };
    var it = places.iterator();
    while (it.next()) |entry| {
        const at = entry.value_ptr.*;
        if (at.y + at.h > offset and at.y < offset + part.rect.h) try expect(built.contains(entry.key_ptr.*));
    }
}

pub fn makeRooms(a: std.mem.Allocator, count: usize) ![]Inbox.Room {
    const rooms = try a.alloc(Inbox.Room, count);
    for (rooms, 0..) |*room, i| room.* = .{
        .id = try std.fmt.allocPrint(a, "!room{d}:example.org", .{i}),
        .title = try std.fmt.allocPrint(a, "Room {d:0>5}", .{i}),
        .encrypted = i % 3 == 0,
        .notification_count = if (i % 5 == 0) 3 else 0,
        .highlight_count = if (i % 7 == 0) 1 else 0,
        .marked_unread = i % 11 == 0,
        .joined_member_count = 20,
        .direct_user = if (i % 4 == 1) "@friend:example.org" else null,
        .notify_mode = .mentions,
        .favourite = i % 50 == 7,
        .low_priority = i % 50 == 9,
        .tags = if (i % 50 == 11) &.{"u.work"} else &.{},
        .rtc = if (i % 13 == 0) .{ .participant_count = 2 } else null,
    };
    return rooms;
}

const Pair = struct {
    arena: std.heap.ArenaAllocator,
    rooms: []Inbox.Room,
    all: Window,
    some: Window,

    fn start(self: *Pair, count: usize) !void {
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        self.rooms = try makeRooms(self.arena.allocator(), count);
        try self.all.start(@floatFromInt(1000 + count * 60), self.rooms);
        errdefer self.all.deinit();
        try self.some.start(700, self.rooms);
    }

    fn deinit(self: *Pair) void {
        self.all.deinit();
        self.some.deinit();
        self.arena.deinit();
    }

    fn windows(self: *Pair) [2]*Window {
        return .{ &self.all, &self.some };
    }

    /// At both ends, and at places between them.
    fn check(self: *Pair) !void {
        for (self.windows()) |window| window.frame();
        const max = self.some.tester.ctx.scroll_max.get((try self.some.list()).id) orelse 0;
        for ([_]f32{ 0, 0.013, 0.31, 0.5, 0.77, 0.999, 1, 0.2 }) |part| {
            try self.some.scrollTo(max * part);
            try expectSame(&self.all, &self.some);
        }
    }
};

test "a long room list builds the rows in view only, and they are where they were" {
    var pair: Pair = undefined;
    try pair.start(600);
    defer pair.deinit();
    try expect(pair.all.tester.ctx.nodes.items.len > 5000);
    try expect(pair.some.tester.ctx.nodes.items.len < 1200);
    try pair.check();
    // A second line makes a row higher.
    for (pair.windows()) |window| for ([_]usize{ 2, 100, 101, 350, 599 }) |i| {
        const draft = try window.ws.drafts.getOrPutValue(gpa, try gpa.dupe(u8, pair.rooms[i].id), .{});
        draft.value_ptr.buffer.set("Not sent yet");
    };
    for (std.enums.values(design.Density)) |density| for ([_]bool{ false, true }) |compact| {
        for (pair.windows()) |window| {
            window.ws.customization.density = density;
            window.ws.settings.compact_sidebar = compact;
        }
        try pair.check();
    };
    for ([_]f32{ 0.85, 1.25 }) |scale| for ([_]bool{ false, true }) |rtl| {
        for (pair.windows()) |window| {
            window.ws.customization.font_scale = scale;
            window.ws.customization.rtl = rtl;
        }
        try pair.check();
    };
    for (pair.windows()) |window| {
        window.ws.customization = .{};
        window.frame();
    }
    // Folded and filtered, also while it is scrolled further than what is left.
    try pair.some.scrollTo(1_000_000);
    for (pair.windows()) |window| {
        window.ws.settings.sections.toggle(.{ .kind = .direct });
        window.ws.settings.sections.toggle(.{ .kind = .custom, .tag = "u.work" });
        window.tester.frame();
    }
    try expectSame(&pair.all, &pair.some);
    try pair.check();
    for (pair.windows()) |window| {
        window.ws.query.set("room 001");
        window.tester.frame();
    }
    try expectSame(&pair.all, &pair.some);
    try pair.check();
}

test "a new invite moves the long room list at once" {
    var pair: Pair = undefined;
    try pair.start(300);
    defer pair.deinit();
    var invites = [_]Inbox.Invite{
        .{ .room_id = "!one:example.org", .title = "One" },
        .{ .room_id = "!two:example.org", .title = "Two" },
        .{ .room_id = "!three:example.org", .title = "Three" },
        .{ .room_id = "!four:example.org", .title = "Four" },
    };
    try pair.some.scrollTo(4000);
    for (pair.windows()) |window| {
        window.ws.worker.rooms.invites = &invites;
        window.tester.frame();
    }
    try expectSame(&pair.all, &pair.some);
    try pair.check();
}

test "Tab goes through a long room list as if every row were there" {
    var pair: Pair = undefined;
    try pair.start(120);
    defer pair.deinit();
    for (pair.windows()) |window| {
        window.ws.settings.sections.toggle(.{ .kind = .low_priority });
        window.frame();
    }
    const c = &pair.some.tester.ctx;
    var in_list: usize = 0;
    for ([_]bool{ false, true }) |back| for (0..330) |_| {
        for (pair.windows()) |window| {
            window.tester.ctx.input.shift = back;
            window.tester.key(.tab);
            window.tester.ctx.input.shift = false;
            window.tester.frame();
        }
        try expectEqual(pair.all.tester.ctx.focus, c.focus);
        const at = for (c.nodes.items, 0..) |node, i| {
            if (node.id == c.focus) break i;
        } else continue;
        if (!pair.some.isIn(try pair.some.list(), at)) continue;
        in_list += 1;
        try expect(try pair.some.isFocusInView());
    };
    try expect(in_list > 150);
}

test "the row with the keyboard stays, however far the list scrolls" {
    var pair: Pair = undefined;
    try pair.start(400);
    defer pair.deinit();
    const window = &pair.some;
    const t = &window.tester;
    const row = t.findText("Room 00007") orelse return error.NoRow;
    t.down(row.x + 2, row.y + 2);
    const focus = t.ctx.focus;
    // Dragged to the lower edge, the list goes on under it.
    t.move(row.x + 20, row.y + 40);
    const box = (try window.list()).*;
    t.move(box.rect.x + 40, box.rect.y + box.rect.h - 8);
    for (0..250) |_| t.frame();
    try expect((t.ctx.scroll.get(box.id) orelse 0) > 1200);
    try expect(ui.dragging(&t.ctx) != null);
    // Given up, so that nothing lands.
    t.ctx.payload_drag = .{};
    t.up();
    try expectEqual(focus, t.ctx.focus);
    try window.scrollTo(9000);
    window.frame();
    try expectEqual(focus, t.ctx.focus);
    // Also under a dialog, which gives it back.
    window.ws.create.open(&t.ctx, .room, null);
    window.frame();
    try expect(t.ctx.focus != focus);
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    window.frame();
    try expectEqual(focus, t.ctx.focus);
    t.key(.enter);
    window.frame();
    try expectEqualStrings(pair.rooms[7].id, window.ws.selected.?);
}

test "an open Space lists its rooms in its order" {
    var pair: Pair = undefined;
    try pair.start(200);
    defer pair.deinit();
    const a = pair.arena.allocator();
    var reachable: std.ArrayList(Text) = .empty;
    var children: std.ArrayList(Inbox.SpaceChild) = .empty;
    for (pair.rooms, 0..) |room, i| {
        if (i % 3 != 0) try reachable.append(a, room.id);
        // Some are only listed, some only reached, and some have no order.
        if (i % 4 != 0) try children.append(a, .{ .id = room.id, .order = if (i % 5 == 0) null else try std.fmt.allocPrint(a, "{d:0>4}", .{1000 - i / 2}) });
    }
    // The first one counts.
    try children.append(a, .{ .id = pair.rooms[2].id, .order = "zzz" });
    try reachable.append(a, "!elsewhere:example.org");
    try reachable.append(a, pair.rooms[1].id);
    const space: Inbox.Space = .{ .id = "!space:example.org", .title = "Space", .reachable = reachable.items, .children = children.items };
    const ws = &pair.some.ws;
    for ([_]?Inbox.Space{ null, space }) |open| for (std.enums.values(Workspace.RoomFilter)) |filter| {
        ws.room_filter = filter;
        // The plain way: whole rooms, stable, and a walk through the Space for each.
        var want: std.ArrayList(Inbox.Room) = .empty;
        for (pair.rooms) |room| {
            if (open) |s| if (!s.contains(room.id)) continue;
            const direct = room.direct_user != null;
            if (switch (filter) {
                .all => true,
                .unread => room.isUnread(),
                .direct => direct,
                .rooms => !direct,
                .mentions => room.highlight_count > 0,
            }) try want.append(a, room);
        }
        const Plain = struct {
            sections: @TypeOf(ws.settings.sections),
            space: ?Inbox.Space,

            fn order(self: @This(), room: Inbox.Room) ?Text {
                if (room.favourite) return null;
                return ((self.space orelse return null).child(room.id) orelse return null).order;
            }

            fn isBefore(self: @This(), x: Inbox.Room, y: Inbox.Room) bool {
                if (self.sections.isBefore(.of(x), .of(y))) return true;
                if (self.sections.isBefore(.of(y), .of(x))) return false;
                return Inbox.SpaceChildren.compare(self.order(x), self.order(y)) == .lt;
            }
        };
        std.mem.sort(Inbox.Room, want.items, Plain{ .sections = ws.settings.sections, .space = open }, Plain.isBefore);
        const found = ws.listed(a, pair.rooms, open);
        try expectEqual(want.items.len, found.len);
        for (want.items, found) |x, y| try expectEqualStrings(x.id, y.id);
    };
}

test "the quick switcher builds the rows in view, and the arrows and Tab reach the others" {
    var pair: Pair = undefined;
    try pair.start(300);
    defer pair.deinit();
    const window = &pair.some;
    const t = &window.tester;
    const before = t.ctx.nodes.items.len;
    _ = t.shortcut(.{ .key = 'k', .cmd = true });
    window.frame();
    try expect(window.ws.quick_switcher_open);
    try expect(t.ctx.nodes.items.len < before + 400);
    const box = (try window.list()).*;
    // The empty boxes are as high as the rows, so the last row ends where the list does.
    try window.scrollTo(1_000_000);
    const last = t.ctx.node((try window.list()).last_child).rect;
    try std.testing.expectApproxEqAbs(box.rect.y + box.rect.h - 6, last.y + last.h, 0.6);
    var tops: f32 = 0;
    for ([_]f32{ 0, 1000, 5000 }) |offset| {
        try window.scrollTo(offset);
        const node = try window.list();
        var child = node.first_child;
        var y = node.rect.y + 6 - (t.ctx.scroll.get(node.id) orelse 0);
        while (child != std.math.maxInt(u32)) : (child = t.ctx.node(child).next) {
            const rect = t.ctx.node(child).rect;
            try std.testing.expectApproxEqAbs(y, rect.y, 0.6);
            y += rect.h + 2;
            // No gap in view.
            if (rect.y < node.rect.y + node.rect.h and rect.y + rect.h > node.rect.y) try expect(t.ctx.node(child).first_child != std.math.maxInt(u32));
        }
        // All rows and gaps, wherever it is scrolled to.
        const height = y + (t.ctx.scroll.get(node.id) orelse 0) - node.rect.y;
        if (tops != 0) try std.testing.expectApproxEqAbs(tops, height, 1);
        tops = height;
    }
    // Down leaves the first row, up goes back and around to the last, and Enter opens it.
    try window.scrollTo(5000);
    t.key(.down);
    window.frame();
    try expect(t.ctx.scroll.get(box.id).? < 60);
    t.key(.up);
    window.frame();
    t.key(.up);
    window.frame();
    t.key(.up);
    window.frame();
    t.key(.enter);
    window.frame();
    try expectEqualStrings(pair.rooms[298].id, window.ws.selected.?);

    _ = t.shortcut(.{ .key = 'k', .cmd = true });
    window.frame();
    // Out of the field and past the button that closes it.
    t.ctx.focus = 0;
    var seen: usize = 0;
    for (0..60) |_| {
        t.key(.tab);
        window.frame();
        var label: [16]u8 = undefined;
        if (std.mem.find(u8, window.focusText(), try std.fmt.bufPrint(&label, "Room {d:0>5}", .{seen})) == null) continue;
        try expect(try window.isFocusInView());
        seen += 1;
    }
    try expect(seen > 40);
}
