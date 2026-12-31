//! The call while the user reads somewhere else: a small picture that can be dragged, or a bar if there
//! is no picture or no room for it. The picture stays in the area that it is given, so the composer is
//! never under it, and it is below every menu and dialog.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Controller = @import("../calls/Controller.zig");
const CallView = @import("CallView.zig");
const VideoTile = @import("VideoTile.zig");
const CallOverlay = @This();

const margin = 8;
const bar_h = 38;

/// Where it is, as a part of the free way from the left and from the top. So it stays in its corner
/// when the window changes.
at: ui.Point = .{ .x = 1, .y = 0 },
/// The pointer in the picture, while it is dragged.
grip: ?ui.Point = null,
/// Of the last frame, for `covers`.
id: u64 = 0,

fn sizeIn(c: *const ui.Context) ui.Size {
    const w: f32 = if (c.size.w < design.space.compact_breakpoint) 168 else 256;
    return .{ .w = w, .h = @round(w * 9 / 16) + bar_h };
}

/// Whether the small picture fits into `area`. Otherwise there is the bar.
pub fn fits(c: *const ui.Context, calls: *const Controller, area: ?ui.Rect) bool {
    const room = area orelse return false;
    const size = sizeIn(c);
    const has_picture = for (calls.tracks.items) |track| {
        if (track.kind != .microphone) break true;
    } else false;
    return has_picture and room.w >= size.w + 2 * margin and room.h >= size.h + 2 * margin;
}

pub fn view(self: *CallOverlay, c: *ui.Context, sys: design.System, calls: *Controller, area: ui.Rect) void {
    const size = sizeIn(c);
    const free: ui.Size = .{ .w = area.w - size.w - 2 * margin, .h = area.h - size.h - 2 * margin };
    if (self.grip) |grip| {
        self.at = .{
            .x = std.math.clamp((c.input.mouse.x - grip.x - area.x - margin) / @max(1, free.w), 0, 1),
            .y = std.math.clamp((c.input.mouse.y - grip.y - area.y - margin) / @max(1, free.h), 0, 1),
        };
        if (!c.input.down) self.grip = null;
    }
    const x = area.x + margin + self.at.x * free.w;
    const y = area.y + margin + self.at.y * free.h;
    ui.key(c, "call-pip");
    const box = ui.div(c).fixed().offset(x, y).size(size.w, size.h).layer(5).column().rounded(sys.radius)
        .bg(sys.tokens.surface_low).border(sys.tokens.outline).borderW(1).shadowLg().clip().occlude();
    defer box.end();
    self.id = c.node(box.index).id;
    ui.access.describe(c, box.index, .{ .role = .group, .label = sys.fmt(c, "Call with {s}", .{design.clip(calls.title())}), .expose_controls = true });
    const stage = ui.div(c).size(size.w, size.h - bar_h);
    const hit = c.interact(stage.index, .{});
    if (hit.pressed and c.input.pressed and self.grip == null) self.grip = .{ .x = c.input.mouse.x - x, .y = c.input.mouse.y - y };
    if (hit.double_clicked) open(c, calls);
    var tile = CallView.peerTile(calls, "tile-pip", .{ .w = size.w, .h = size.h - bar_h }, true);
    if (calls.find(.screen, false)) |shared| {
        tile.track = shared;
        tile.is_screen = true;
        tile.camera_off = false;
    }
    VideoTile.view(c, sys, tile);
    stage.end();
    const line = ui.div(c).row().wFull().h(bar_h).px(6).gap(2).itemsCenter();
    defer line.end();
    const words = ui.div(c).column().grow().minW(0);
    CallView.status(c, sys, calls);
    words.end();
    buttons(c, sys, calls);
}

/// Once the frame has its layout: whether it is over `other`, which grew since the frame before.
pub fn covers(self: *const CallOverlay, c: *const ui.Context, other: ui.Rect) bool {
    const own = c.rects.get(self.id) orelse return false;
    return own.y + own.h > other.y and own.x < other.x + other.w and own.x + own.w > other.x and own.y < other.y + other.h;
}

/// Takes space of its own, at the top, when the sidebar is hidden.
pub fn bar(c: *ui.Context, sys: design.System, calls: *Controller) void {
    const tk = sys.tokens;
    ui.key(c, "call-bar");
    const line = ui.div(c).row().wFull().h(44).px(12).gap(8).itemsCenter().bg(tk.surface_high);
    defer line.end();
    ui.access.describe(c, line.index, .{ .role = .group, .label = sys.fmt(c, "Call with {s}", .{design.clip(calls.title())}), .expose_controls = true });
    design.icon(c, if (calls.call.state == .ended) .phone_off else .phone, 16, sys.theme.text);
    const words = ui.div(c).column().grow().minW(0);
    ui.text(c, design.clip(calls.title()), .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
    CallView.status(c, sys, calls);
    words.end();
    buttons(c, sys, calls);
}

/// Docked in the sidebar right above the user bar, like Discord.
pub fn dock(c: *ui.Context, sys: design.System, calls: *Controller) void {
    const tk = sys.tokens;
    design.hLine(c, tk.outline_variant);
    ui.key(c, "call-dock");
    const box = ui.div(c).column().wFull().px(10).py(8).gap(6).bg(tk.surface_lowest);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .group, .label = sys.fmt(c, "Call with {s}", .{design.clip(calls.title())}), .expose_controls = true });
    {
        const top = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer top.end();
        const tone = if (calls.call.state == .ended) design.toneColors(sys, .neutral) else design.toneColors(sys, .success);
        design.icon(c, if (calls.call.state == .ended) .phone_off else .phone, 14, tone.fg);
        const words = ui.div(c).column().grow().minW(0).gap(1);
        ui.text(c, design.clip(calls.title()), .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
        CallView.status(c, sys, calls);
        words.end();
    }
    const controls = ui.div(c).row().wFull().itemsCenter().gap(4);
    buttons(c, sys, calls);
    controls.end();
}

fn buttons(c: *ui.Context, sys: design.System, calls: *Controller) void {
    if (!calls.call.isLive()) {
        if (design.iconButton(c, "call-mini-close", .close, false, sys, sys.t("Close"))) calls.dismiss();
        return;
    }
    const muted = calls.call.muted;
    const label = if (muted) sys.t("Turn the microphone on") else sys.t("Turn the microphone off");
    const at = c.nodes.items.len;
    if (design.iconButton(c, "call-mini-mute", if (muted) .microphone_off else .microphone, muted, sys, label)) calls.setMuted(!muted);
    design.tipKeys(c, sys, at, label, .mute);
    if (design.iconButton(c, "call-mini-open", .expand, false, sys, sys.t("Open the call"))) open(c, calls);
    if (design.iconButton(c, "call-mini-end", .phone_off, false, sys, sys.t("End the call"))) calls.hangup();
}

fn open(c: *ui.Context, calls: *Controller) void {
    calls.is_full = true;
    c.changed = true;
}
