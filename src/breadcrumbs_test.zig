//! The bar of recent rooms, alone and in the window against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const Breadcrumbs = @import("ui/Breadcrumbs.zig");
const Preferences = @import("Preferences.zig");
const design = @import("design.zig");
const App = @import("moderation_test.zig").App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";

fn expectIds(crumbs: *const Breadcrumbs, wanted: []const Text) !void {
    try expectEqual(wanted.len, crumbs.ids.items.len);
    for (wanted, crumbs.ids.items) |id, found| try expectEqualStrings(id, found);
}

test "the latest room comes first, each once, and the oldest makes place" {
    var crumbs: Breadcrumbs = .{};
    defer crumbs.deinit();
    for ([_]Text{ "a", "b", "c", "c", "a" }) |id| crumbs.record(id);
    try expectIds(&crumbs, &.{ "a", "c", "b" });
    for ([_]Text{ "d", "e", "f", "g", "h", "i" }) |id| crumbs.record(id);
    try expectIds(&crumbs, &.{ "i", "h", "g", "f", "e", "d", "a", "c" });
    // The last one goes to the front without losing another.
    crumbs.record("c");
    try expectIds(&crumbs, &.{ "c", "i", "h", "g", "f", "e", "d", "a" });

    // Rooms that were left, and a chat with somebody who is ignored now.
    crumbs.prune(&.{ .{ .id = "a", .title = "A" }, .{ .id = "g", .title = "G", .direct_user = bob }, .{ .id = "h", .title = "H", .direct_user = alice } }, &.{bob});
    try expectIds(&crumbs, &.{ "h", "a" });
    crumbs.deinit();
    try expectIds(&crumbs, &.{});
}

fn labelled(app: *App, label: Text) ?ui.Rect {
    for (app.tester.ctx.a11y_items.items) |item| {
        if (std.mem.eql(u8, item.label, label)) return app.tester.ctx.rects.get(item.id);
    }
    return null;
}

fn hasBar(app: *App) bool {
    for (app.tester.ctx.a11y_items.items) |item| if (std.mem.startsWith(u8, item.label, "Go to ")) return true;
    return false;
}

fn wait(app: *App, comptime ready: fn (*App) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (ready(app)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn isNamed(app: *App) bool {
    var named: usize = 0;
    for (app.state.workspace.worker.rooms.items) |r| named += @intFromBool(r.title.len == 5);
    return named == 2;
}

fn nameRooms(app: *App) !void {
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Cedar\"}");
    try app.hub.setState(other, "m.room.name", "", alice, "{\"name\":\"Aspen\"}");
    try wait(app, isNamed);
}

test "a chip goes to its room, and tells what is unread" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    try nameRooms(&app);
    workspace.breadcrumbs.deinit();
    app.frame();
    // One room is nothing to go back to.
    try expectIds(&workspace.breadcrumbs, &.{room});
    try expect(!hasBar(&app));

    try app.open(other);
    app.frame();
    try expectIds(&workspace.breadcrumbs, &.{ other, room });
    const chip = labelled(&app, "Go to Cedar").?;
    // The open one is first, and both are above the list.
    try expect(labelled(&app, "Go to Aspen").?.x < chip.x);
    try expect(chip.y + chip.h < app.tester.findText("Aspen").?.y);

    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.unread = .{ .room = room, .count = 2 };
    }
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return labelled(x, "Go to Cedar, unread") != null or labelled(x, "Go to Cedar, mentioned") != null;
        }
    }.ready);

    workspace.main_view = .home;
    app.frame();
    const now = labelled(&app, "Go to Cedar, unread") orelse labelled(&app, "Go to Cedar, mentioned").?;
    app.tester.click(now.x + now.w / 2, now.y + now.h / 2);
    app.frame();
    app.frame();
    try expect(workspace.main_view == .timeline);
    try expectEqualStrings(room, workspace.selected.?);
    try expectIds(&workspace.breadcrumbs, &.{ room, other });

    // In a narrow window the bar is over the list too, and leads to the room.
    app.tester.resize(400, 900);
    workspace.show_room = false;
    app.frame();
    try app.clickLabel("Go to Aspen");
    app.frame();
    try expect(workspace.show_room);
    try expectEqualStrings(other, workspace.selected.?);
}

test "eight chips fit in the narrowest list, in every theme" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const Scene = struct {
        crumbs: Breadcrumbs = .{},
        avatars: @import("ui/Avatars.zig") = .{},
        preset: usize = 0,
        rooms: [Breadcrumbs.max]Inbox.Room = undefined,

        fn view(self: *@This(), c: *ui.Context) void {
            const list = ui.div(c).column().w(256).hFull();
            defer list.end();
            const sys = design.presets[self.preset];
            sys.apply(c);
            _ = self.crumbs.view(c, sys, &self.rooms, "a", &self.avatars);
        }
    };
    var scene: Scene = .{};
    defer scene.crumbs.deinit();
    for (&scene.rooms, "abcdefgh") |*r, *id| {
        r.* = .{ .id = id[0..1], .title = id[0..1], .highlight_count = 1 };
        scene.crumbs.record(r.id);
    }
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 600, .height = 300 });
    defer tester.deinit();
    for (0..design.presets.len) |preset| {
        scene.preset = preset;
        tester.ctx.changed = true;
        tester.settle(0.1);
        var count: usize = 0;
        for (tester.ctx.a11y_items.items) |item| {
            if (!std.mem.startsWith(u8, item.label, "Go to ")) continue;
            const rect = tester.ctx.rects.get(item.id).?;
            try expect(rect.x >= 0 and rect.x + rect.w <= 256 and rect.w >= 24 and rect.h >= 24);
            count += 1;
        }
        try expectEqual(Breadcrumbs.max, count);
    }
}

test "a room that was left goes from the bar, and all of them with the session" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    try app.open(other);
    try app.open(room);
    app.frame();
    try expectEqual(2, workspace.breadcrumbs.ids.items.len);
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.left = other;
    }
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"bye\"}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.state.workspace.worker.rooms.items.len == 1;
        }
    }.ready);
    try expectIds(&workspace.breadcrumbs, &.{room});
    try expect(!hasBar(&app));

    workspace.resetSession(io, &app.tester.ctx);
    try expectIds(&workspace.breadcrumbs, &.{});
}

test "the chat settings hide the bar, also after the next start" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const workspace = &app.state.workspace;
    try app.open(other);
    app.frame();
    try expect(hasBar(&app));
    workspace.settings.is_open = true;
    workspace.settings.tab = .chat;
    app.frame();
    const toggle = "Show recent rooms bar";
    try app.waitText(toggle);
    // It is far down on the tab.
    const at = app.tester.findText(toggle).?;
    app.tester.scroll(at.x, 700, 700 - at.y);
    app.frame();
    try app.click(toggle);
    try expect(!workspace.settings.show_breadcrumbs);
    workspace.settings.is_open = false;
    app.frame();
    try expect(!hasBar(&app));
    // They are still noted, for when it is back.
    try expectEqual(2, workspace.breadcrumbs.ids.items.len);

    var first: Preferences = .{};
    _ = first.load(io, app.root);
    const now: Preferences.Choices = .{ .app = workspace.settings.choices() };
    while (first.step(io, app.root, now) == .waiting) {}
    var second: Preferences = .{};
    try expect(!second.load(io, app.root).app.show_breadcrumbs);
    try expect((Preferences.Choices{}).app.show_breadcrumbs);
}
