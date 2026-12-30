//! How wide the room list and the side panel are, and the handles at their edges that change it.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Sidebars = @This();

const list_min = 200;
const list_max = 480;
/// Its tabs and a thread still fit.
const panel_min = 300;
const panel_max = 640;
/// What stays in view beside a panel that lies over the conversation.
const beside_panel = 48;
const step = 16;

/// Kept for the next start. The widths are zero as long as nobody changed them.
pub const Choices = struct {
    list: u16 = 0,
    panel: u16 = 0,
    is_list_hidden: bool = false,

    pub fn valid(self: Choices) Choices {
        var next = self;
        if (next.list != 0) next.list = std.math.clamp(next.list, list_min, list_max);
        if (next.panel != 0) next.panel = std.math.clamp(next.panel, panel_min, panel_max);
        return next;
    }
};

pub const Side = enum { list, panel };

/// What a drag began with.
drag: ?struct { side: Side, from: f32, width: f32 } = null,

/// The widths in a window of `window` points. The messages keep their room, so a smaller window makes
/// the sidebars narrower and a larger one gives their width back.
pub const Widths = struct {
    list: f32,
    list_limit: f32,
    panel: f32,
    panel_least: f32,
    panel_limit: f32,
    /// Whether the panel and the messages both have room, or it lies over a part of them.
    is_beside: bool,

    pub fn of(chosen: Choices, window: f32, is_compact: bool, font_scale: f32) Widths {
        // Three lines are between the parts.
        const free = window - design.space.rail - design.space.conversation_min - 3;
        const usual: f32 = if (is_compact) 232 else if (window < 1100) 256 else design.space.sidebar_default;
        const list_limit = @max(list_min, @min(list_max, free));
        const list: f32 = if (chosen.is_list_hidden) 0 else std.math.clamp(if (chosen.list == 0) usual else @as(f32, @floatFromInt(chosen.list)), list_min, list_limit);

        // Larger text needs more of it, first of all the tabs.
        const scale = std.math.clamp(font_scale, 1, 1.25);
        const least = @round(panel_min * scale);
        const usual_panel = @round((if (window >= 1120) design.space.thread_panel else design.space.side_panel) * scale);
        const left = free - list;
        const panel_limit = @max(least, @min(panel_max, if (left >= least) left else left + design.space.conversation_min - beside_panel));
        const panel = std.math.clamp(if (chosen.panel == 0) usual_panel else @as(f32, @floatFromInt(chosen.panel)), least, panel_limit);
        return .{
            .list = list,
            .list_limit = list_limit,
            .panel = panel,
            .is_beside = panel <= left,
            .panel_least = least,
            .panel_limit = panel_limit,
        };
    }
};

/// The line between two parts of the window, which moves with the pointer and the keyboard. A double
/// click or Enter gives the usual width back.
pub fn handle(self: *Sidebars, c: *ui.Context, sys: design.System, side: Side, widths: Widths, choices: *Choices) void {
    const chosen, const width, const least, const limit = switch (side) {
        .list => .{ &choices.list, widths.list, @as(f32, list_min), widths.list_limit },
        .panel => .{ &choices.panel, widths.panel, widths.panel_least, widths.panel_limit },
    };
    ui.key(c, if (side == .list) "resize-list" else "resize-panel");
    const line = ui.div(c).w(1).hFull().bg(sys.tokens.outline_variant);
    defer line.end();
    // Wider than the line, or nobody could hit it, and over what is on both sides.
    const strip = ui.div(c).absolute().offset(-4, 0).w(9).hFull().px(3).layer(1).control();
    defer strip.end();
    const focus = c.focus;
    const it = c.interact(strip.index, .{ .focusable = true });
    // The pointer leaves the keyboard where it was.
    if (it.pressed and c.input.pressed) c.focus = focus;
    c.adjustable(strip.index, .{
        .role = .splitter,
        .label = if (side == .list) sys.t("Width of the room list") else sys.t("Width of the side panel"),
        .value = c.print("{d:.0}", .{width}),
    });
    if (it.hovered or it.pressed) c.cursor = .resize_left_right;
    if (it.hovered or it.pressed or it.focus_visible) ui.div(c).wFull().hFull().bg(sys.theme.accent).end();

    // To the right the room list gets wider, and the panel at the other side narrower.
    const right: f32 = if ((side == .list) != sys.rtl) 1 else -1;
    var next: ?f32 = null;
    if (it.pressed) {
        if (self.drag == null or self.drag.?.side != side) self.drag = .{ .side = side, .from = c.input.mouse.x, .width = width };
        const drag = self.drag.?;
        if (c.input.mouse.x != drag.from) next = drag.width + (c.input.mouse.x - drag.from) * right;
    } else if (self.drag != null and self.drag.?.side == side) self.drag = null;
    if (it.focused) {
        if (c.shortcut(.{ .key = ui.Shortcut.left })) next = width - step * right;
        if (c.shortcut(.{ .key = ui.Shortcut.right })) next = width + step * right;
        if (c.shortcut(.{ .key = ui.Shortcut.home })) next = least;
        if (c.shortcut(.{ .key = ui.Shortcut.end })) next = limit;
    }
    if (it.a11y_step != 0) next = width + step * @as(f32, @floatFromInt(it.a11y_step));
    if (next) |value| chosen.* = @intFromFloat(@round(std.math.clamp(value, least, limit)));
    if (it.double_clicked or it.clicked and !c.input.released) chosen.* = 0;
    if (next != null or it.double_clicked or it.clicked) c.changed = true;
}
