//! The widths of the room list and the side panel.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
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
