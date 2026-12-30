//! The widths of the room list and the side panel, and the shortcuts that work from everywhere.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const shortcuts = @import("shortcuts.zig");
const desktop = @import("main.zig");
const App = @import("moderation_test.zig").App;
const Sidebars = @import("ui/Sidebars.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Text = []const u8;

const alice = "@alice:matrix.test";
const list_edge = "Width of the room list";
const panel_edge = "Width of the side panel";

fn rectOf(t: *ui.Tester, label: Text) !ui.Rect {
    for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return t.ctx.rects.get(item.id) orelse continue;
    std.debug.print("missing: {s}\n", .{label});
    return error.Missing;
}

fn valueOf(t: *ui.Tester, label: Text) !f32 {
    for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return std.fmt.parseFloat(f32, item.value);
    return error.Missing;
}

fn dragEdge(app: *App, label: Text, by: f32) !void {
    const r = try rectOf(&app.tester, label);
    const x = r.x + r.w / 2;
    app.tester.down(x, 300);
    app.tester.move(x + by / 2, 310);
    app.tester.move(x + by, 320);
    app.tester.up();
    app.frame();
}

fn press(app: *App, action: shortcuts.Action) void {
    const keys = action.keys(.linux);
    _ = app.tester.shortcut(.{ .key = std.ascii.toLower(keys[keys.len - 1]), .cmd = true, .shift = std.mem.find(u8, keys, "Shift") != null });
    app.frame();
}

test "both sidebars follow the pointer at their edge, and a double click gives the usual width back" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    for ([_]bool{ false, true }) |rtl| {
        t.resize(1400, 720);
        ws.customization.rtl = rtl;
        ws.side_panel_open = true;
        app.frame();
        // What was typed into keeps the keyboard.
        const field = ws.draftFor("!room:matrix.test").?.last_id;
        t.ctx.focus = field;
        const right: f32 = if (rtl) -1 else 1;
        try dragEdge(&app, list_edge, 60 * right);
        try expectEqual(340, ws.settings.sidebars.list);
        try dragEdge(&app, panel_edge, -50 * right);
        try expectEqual(410, ws.settings.sidebars.panel);
        try expectEqual(field, t.ctx.focus);
        // The edge is where the pointer let it go.
        const chat = t.ctx.rects.get(ws.chat_id).?;
        try std.testing.expectApproxEqAbs(1400 - design.space.rail - 340 - 410, chat.w, 4);
        const list = try rectOf(t, list_edge);
        try std.testing.expectApproxEqAbs(if (rtl) chat.x + chat.w else chat.x, list.x + list.w / 2, 2);

        // Never so wide that no messages are left, nor so narrow that nothing is.
        try dragEdge(&app, list_edge, 2000 * right);
        try expect(ws.settings.sidebars.list == 480 and t.ctx.rects.get(ws.chat_id).?.w >= design.space.conversation_min);
        try dragEdge(&app, list_edge, -2000 * right);
        try expectEqual(200, ws.settings.sidebars.list);
        try dragEdge(&app, panel_edge, -2000 * right);
        try expect(t.ctx.rects.get(ws.chat_id).?.w >= design.space.conversation_min);
        try dragEdge(&app, panel_edge, 2000 * right);
        try expectEqual(300, ws.settings.sidebars.panel);

        for ([_]Text{ list_edge, panel_edge }) |edge| {
            const r = try rectOf(t, edge);
            t.doubleClick(r.x + 4, 300);
            app.frame();
        }
        try expectEqual(Sidebars.Choices{}, ws.settings.sidebars);
    }
}

test "the edge of a sidebar works with the keyboard and a screen reader" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    t.resize(1400, 720);
    ws.side_panel_open = true;
    app.frame();
    for ([_]Text{ list_edge, panel_edge }, [_]f32{ 1, -1 }) |edge, right| {
        const id = for (t.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, edge)) break item.id;
        } else return error.Missing;
        try expect(std.mem.findScalar(u64, t.ctx.last_focusable_ids.items, id) != null);
        const usual = try valueOf(t, edge);
        t.ctx.focus = id;
        _ = t.shortcut(.{ .key = ui.Shortcut.right });
        app.frame();
        try expectEqual(usual + 16 * right, try valueOf(t, edge));
        t.ctx.a11yStep(id, 1);
        app.frame();
        try expectEqual(usual + 16 * right + 16, try valueOf(t, edge));
        t.key(.enter);
        app.frame();
        try expectEqual(usual, try valueOf(t, edge));
    }
}

test "the side panel is as wide for each of its tabs, and a smaller window shrinks it without losing its width" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.side_panel_open = true;
    for ([_]f32{ 1040, 1240, 1600 }) |window| {
        t.resize(window, 720);
        ws.side_panel_tab = .details;
        app.frame();
        const width = t.ctx.rects.get(ws.chat_id).?.w;
        for (std.enums.values(@TypeOf(ws.side_panel_tab))) |tab| {
            ws.side_panel_tab = tab;
            app.frame();
            try expectEqual(width, t.ctx.rects.get(ws.chat_id).?.w);
        }
    }
    ws.settings.sidebars = .{ .list = 400, .panel = 600 };
    app.frame();
    try expectEqual(600, try valueOf(t, panel_edge));
    for ([_]f32{ 1240, 1000, 780 }) |window| {
        t.resize(window, 720);
        app.frame();
        const chat = t.ctx.rects.get(ws.chat_id).?;
        try expect(chat.w >= design.space.conversation_min);
        const edge = try rectOf(t, panel_edge);
        try expect(edge.x > chat.x and edge.x < window);
    }
    // A page in a narrow one has no edge to move.
    t.resize(600, 720);
    app.frame();
    try std.testing.expectError(error.Missing, rectOf(t, panel_edge));
    t.resize(1600, 720);
    app.frame();
    try expectEqual(600, try valueOf(t, panel_edge));
    try expectEqual(400, try valueOf(t, list_edge));
}

test "shortcuts open and close the sidebars, the pages of a room and the pickers of the composer" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.side_panel_open = false;
    app.frame();
    const draft = ws.draftFor("!room:matrix.test").?;
    draft.focus();
    app.frame();

    press(&app, .room_list);
    try expect(!app.hasLabel("List options") and app.hasLabel("Show the room list"));
    try app.clickLabel("Show the room list");
    try expect(app.hasLabel("List options"));
    press(&app, .room_list);
    _ = t.shortcut(.{ .key = 'f', .cmd = true, .shift = true });
    app.frame();
    try expect(app.hasLabel("List options"));

    press(&app, .side_panel);
    try expect(ws.side_panel_open);
    press(&app, .side_panel);
    try expect(!ws.side_panel_open);
    for ([_]shortcuts.Action{ .members, .threads, .pinned }) |action| {
        press(&app, action);
        try expect(ws.side_panel_open and std.mem.eql(u8, @tagName(ws.side_panel_tab), @tagName(action)));
    }
    press(&app, .pinned);
    try expect(!ws.side_panel_open);

    press(&app, .notifications);
    try expectEqual(.notifications, ws.main_view);
    // From another page the room comes back with it.
    press(&app, .emoji);
    try expect(ws.main_view == .timeline and ws.message_actions.picker_for != null);
    app.escape();
    // None of them wrote anything.
    try std.testing.expectEqualStrings("", draft.text());

    press(&app, .new_message);
    try expect(ws.new_message.is_open);
    // A dialog keeps them to itself.
    press(&app, .notifications);
    try expect(ws.new_message.is_open and ws.main_view == .timeline);
    app.escape();
    press(&app, .help);
    try expect(ws.settings.is_open and ws.settings.tab == .shortcuts);
    app.escape();
}

test "the tooltip of a button has its keys" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    for ([_]Text{ "Side panel", "Hide the room list", "Attach a photo or video", "Insert emoji" }, [_]shortcuts.Action{ .side_panel, .room_list, .upload, .emoji }) |label, action| {
        const r = try rectOf(&app.tester, label);
        app.tester.moveTo(r.x + r.w / 2, r.y + r.h / 2);
        app.tester.advance(1);
        const tip = try std.fmt.allocPrint(std.testing.allocator, "{s} ({s})", .{ label, action.keys(.linux) });
        defer std.testing.allocator.free(tip);
        try expect(app.tester.hasText(tip));
    }
}

test "no two shortcuts are the same, and each is in the list that the settings show" {
    const known = [_]Text{ "Ctrl+K", "Ctrl+Shift+P", "Ctrl+F", "Ctrl+Shift+F", "Ctrl+,", "Ctrl+.", "Ctrl+;", "Ctrl+Enter", "Ctrl+A", "Ctrl+C", "Ctrl+V", "Ctrl+X", "Ctrl+Z", "Ctrl+Y", "Ctrl+Shift+Z", "Ctrl+Shift+V", "Ctrl+Q", "Ctrl+W", "Ctrl+H", "Ctrl+M" };
    const actions = comptime std.enums.values(shortcuts.Action);
    for (actions, 0..) |action, i| {
        for (known) |other| try expect(!std.mem.eql(u8, action.keys(.linux), other));
        for (actions[0..i]) |other| try expect(!std.mem.eql(u8, action.keys(.linux), other.keys(.linux)));
        try expect(std.mem.startsWith(u8, action.keys(.macos), "Cmd+"));
    }
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    app.tester.resize(1040, 1600);
    press(&app, .help);
    for (actions) |action| {
        try expect(app.tester.hasText(action.label()));
        try expect(app.tester.hasText(action.keys(.linux)));
    }
}
