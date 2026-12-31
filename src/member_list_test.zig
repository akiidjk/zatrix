//! The members in the side panel and in the settings of a room, with more of them than fit. As in
//! `room_list_test.zig`, a window that is high enough to show them all tells what a normal one has to show.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const Workspace = @import("Workspace.zig");
const room_list = @import("room_list_test.zig");
const Window = room_list.Window;
const Text = []const u8;
const gpa = std.heap.c_allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The index of the room that `Window` opens.
const open_room = 3;

const Place = enum { panel, dialog };

/// What strangers can call themselves. None of it makes a row higher.
const names = [_]Text{ "", "👩🏽‍🚀 🚀", "שלום مرحبا", "漢字かな", "Two\nlines", "A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name A long name " };

/// Some have no name, and the user is among them.
fn makeMembers(a: std.mem.Allocator, count: usize) ![]Inbox.RoomMember {
    const members = try a.alloc(Inbox.RoomMember, count);
    for (members, 0..) |*member, i| member.* = .{
        .user_id = if (i == 5) "@me:example.org" else try std.fmt.allocPrint(a, "@user{d:0>5}:example.org", .{i}),
        .display_name = if (i % 7 == 3) null else if (i % 11 == 7) names[i / 11 % names.len] else try std.fmt.allocPrint(a, "Person {d:0>5}", .{i}),
    };
    return members;
}

const Pair = struct {
    arena: std.heap.ArenaAllocator,
    rooms: [5]Inbox.Room,
    all: Window,
    some: Window,

    fn start(self: *Pair, count: usize, place: Place) !void {
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        for (&self.rooms, 0..) |*room, i| room.* = .{
            .id = try std.fmt.allocPrint(a, "!room{d}:example.org", .{i}),
            .title = try std.fmt.allocPrint(a, "Room {d}", .{i}),
        };
        try self.setMembers(try makeMembers(a, count));
        try self.all.start(@floatFromInt(1000 + count * 120), &self.rooms);
        errdefer self.all.deinit();
        try self.some.start(700, &self.rooms);
        errdefer self.some.deinit();
        for (self.windows()) |window| {
            switch (place) {
                .panel => {
                    window.ws.side_panel_open = true;
                    window.ws.side_panel_tab = .members;
                },
                .dialog => {
                    window.ws.managed_id = try gpa.dupe(u8, self.rooms[open_room].id);
                    window.ws.manage_tab = .members;
                },
            }
            window.tester.ctx.changed = true;
            window.frame();
        }
    }

    fn setMembers(self: *Pair, members: []const Inbox.RoomMember) !void {
        self.rooms[open_room].members = members;
        self.rooms[open_room].joined_member_count = members.len;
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
            try room_list.expectSame(&self.all, &self.some);
        }
    }
};

fn devicesOf(user_id: Text, count: usize) !Workspace.InspectedDevices {
    const devices = try gpa.alloc(Workspace.InspectedDevices.DeviceEntry, count);
    for (devices, 0..) |*device, i| device.* = .{ .device_id = try std.fmt.allocPrint(gpa, "DEVICE{d}", .{i}) };
    return .{ .user_id = try gpa.dupe(u8, user_id), .devices = devices };
}

test "a long member list builds the rows in view only, and they are where they were" {
    for (std.enums.values(Place)) |place| {
        var pair: Pair = undefined;
        try pair.start(400, place);
        defer pair.deinit();
        try expect(pair.all.tester.ctx.nodes.items.len > 400 * 6);
        try expect(pair.some.tester.ctx.nodes.items.len < 700);
        try pair.check();
        for ([_]f32{ 0.85, 1.25 }) |scale| for ([_]bool{ false, true }) |rtl| {
            for (pair.windows()) |window| {
                window.ws.customization.font_scale = scale;
                window.ws.customization.rtl = rtl;
            }
            try pair.check();
        };
        // With the buttons for encryption.
        if (Inbox.Crypto.enabled) {
            for (pair.windows()) |window| {
                window.ws.worker.crypto.status.store(.ready, .release);
                window.tester.ctx.changed = true;
            }
            try pair.check();
            for (pair.windows()) |window| window.ws.worker.crypto.status.store(.closed, .release);
        }
    }
}

test "members come and go while their list is scrolled down" {
    for (std.enums.values(Place)) |place| {
        var pair: Pair = undefined;
        try pair.start(400, place);
        defer pair.deinit();
        const members = pair.rooms[open_room].members;
        // Without the user, with fewer than fit, with nobody, and with all again.
        for ([_][]const Inbox.RoomMember{ members[20..], members[0..250], members[5..6], members[0..9], &.{}, members[1..], members }) |now| {
            try pair.some.scrollTo(1_000_000);
            try pair.setMembers(now);
            for (pair.windows()) |window| window.tester.frame();
            try room_list.expectSame(&pair.all, &pair.some);
            try pair.check();
        }
    }
}

test "the devices of a member keep their place in a long list" {
    var pair: Pair = undefined;
    try pair.start(300, .panel);
    defer pair.deinit();
    // They arrive while the list shows others, far below and far above.
    for ([_]usize{ 20, 280, 150 }) |index| {
        try pair.some.scrollTo(8000);
        for (pair.windows()) |window| {
            if (window.ws.inspected_devices) |*old| old.deinit();
            window.ws.inspected_devices = try devicesOf(pair.rooms[open_room].members[index].user_id, 12);
            window.tester.ctx.changed = true;
            window.tester.settle(0.1);
        }
        try room_list.expectSame(&pair.all, &pair.some);
        try pair.check();
    }
}

test "Tab goes through a long member list as if every row were there" {
    for (std.enums.values(Place)) |place| {
        var pair: Pair = undefined;
        try pair.start(80, place);
        defer pair.deinit();
        const c = &pair.some.tester.ctx;
        var in_list: usize = 0;
        for ([_]bool{ false, true }) |back| for (0..150) |_| {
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
        try expect(in_list > 80);
    }
}

test "the row with the keyboard stays, however far the member list scrolls" {
    for (std.enums.values(Place)) |place| {
        var pair: Pair = undefined;
        try pair.start(400, place);
        defer pair.deinit();
        const window = &pair.some;
        const t = &window.tester;
        const focus = for (t.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, "Person 00004")) break item.id;
        } else return error.NoRow;
        t.ctx.focus = focus;
        window.frame();
        try window.scrollTo(9000);
        window.frame();
        try expectEqual(focus, t.ctx.focus);
        if (place == .panel) {
            // Also under a dialog, which gives it back.
            _ = t.shortcut(.{ .key = 'k', .cmd = true });
            window.frame();
            try expect(window.ws.quick_switcher_open and t.ctx.focus != focus);
            _ = t.shortcut(.{ .key = ui.Shortcut.escape });
            window.frame();
            try expectEqual(focus, t.ctx.focus);
        }
        t.key(.enter);
        window.frame();
        try expectEqualStrings("@user00004:example.org", window.ws.moderation.member.?);
        // A click on a row that came into view with the scroll opens the card of that member.
        _ = t.shortcut(.{ .key = ui.Shortcut.escape });
        window.frame();
        try expectEqual(null, window.ws.moderation.member);
        const box = (try window.list()).rect;
        const row = for (t.ctx.a11y_items.items) |item| {
            const rect = t.ctx.rects.get(item.id) orelse continue;
            if (std.mem.startsWith(u8, item.label, "Person ") and rect.x >= box.x and rect.y > box.y + 100 and rect.y + rect.h < box.y + box.h) break .{ .label = try pair.arena.allocator().dupe(u8, item.label), .rect = rect };
        } else return error.NoRow;
        t.click(row.rect.x + row.rect.w / 2, row.rect.y + row.rect.h / 2);
        window.frame();
        const chosen = window.ws.moderation.member orelse return error.NoCard;
        try expectEqualStrings(row.label["Person ".len..], chosen["@user".len..][0..5]);
        try expect(!std.mem.eql(u8, chosen, "@user00004:example.org"));
    }
}

test "a frame with ten thousand members is as small as one with a hundred" {
    for (std.enums.values(Place)) |place| {
        var nodes: [2]usize = undefined;
        for (&nodes, [_]usize{ 100, 10_000 }) |*count, members| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var rooms: [5]Inbox.Room = @splat(.{ .id = "!other:example.org", .title = "Other" });
            rooms[open_room] = .{ .id = "!open:example.org", .title = "Open", .members = try makeMembers(arena.allocator(), members) };
            var window: Window = undefined;
            try window.start(700, &rooms);
            defer window.deinit();
            if (place == .panel) {
                window.ws.side_panel_open = true;
                window.ws.side_panel_tab = .members;
            } else {
                window.ws.managed_id = try gpa.dupe(u8, rooms[open_room].id);
                window.ws.manage_tab = .members;
            }
            // From the first frame on.
            window.tester.frame();
            count.* = window.tester.ctx.nodes.items.len;
        }
        try expect(nodes[1] <= nodes[0] + 60);
    }
}
