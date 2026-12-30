//! One picture over the whole window, to look at closely: the wheel, a pinch, + and - or a click zoom,
//! dragging moves it, and Escape or a click beside it closes it.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const ImageCache = @import("ImageCache.zig");
const session_mod = @import("../session.zig");
const PictureViewer = @This();
const Text = []const u8;

const bar_height = 48;
/// How far a click and the buttons go.
const step = 2.5;
const max_zoom = 8;

/// Owns `shown`. An encrypted source has the key of its file.
arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
shown: ?Shown = null,
/// 1 is the whole picture in the window.
zoom: f32 = 1,
/// The point of the picture, 0 to 1, in the middle of the window.
center: ui.Point = middle,
drag: ?struct { from: ui.Point, center: ui.Point, moved: bool = false } = null,

const middle: ui.Point = .{ .x = 0.5, .y = 0.5 };
const Shown = struct {
    key: Text,
    /// Of what the list showed, until the whole picture is here.
    preview_key: Text,
    /// What the sender says of the size.
    info: matrix.media_events.MediaInfo,
    label: Text,
    source: matrix.media_events.Source,
    /// The room it was opened in. In another one it closes.
    room: u64,
};

pub fn deinit(self: *PictureViewer) void {
    self.arena.deinit();
}

pub fn open(self: *PictureViewer, c: *ui.Context, content: matrix.media_events.MediaContent, preview_key: Text, room: ?Text) void {
    self.close(c);
    const a = self.arena.allocator();
    var buffer: [256]u8 = undefined;
    const key = ImageCache.sourceKey(&buffer, content.source) orelse return;
    self.shown = .{
        .key = a.dupe(u8, key) catch return,
        .preview_key = a.dupe(u8, preview_key) catch return,
        .info = if (content.info) |info| .{ .w = info.w, .h = info.h } else .{},
        .label = a.dupe(u8, content.filename orelse content.body) catch return,
        .source = Inbox.Action.clone(a, content.source) catch return,
        .room = roomKey(room),
    };
    // The field that had it must not get what is typed now.
    c.focus = 0;
    c.changed = true;
}

pub fn close(self: *PictureViewer, c: *ui.Context) void {
    if (self.shown == null) return;
    c.changed = true;
    _ = self.arena.reset(.free_all);
    self.* = .{ .arena = self.arena };
}

fn roomKey(room: ?Text) u64 {
    return std.hash.Wyhash.hash(0, room orelse "");
}

/// Takes the keyboard while it is open. False if it is closed.
pub fn keys(self: *PictureViewer, c: *ui.Context) bool {
    if (self.shown == null) return false;
    if (c.shortcut(.{ .key = ui.Shortcut.escape })) {
        self.close(c);
        return true;
    }
    for (c.input.chars) |char| switch (char) {
        '+', '=' => self.zoomTo(self.zoom * 1.5),
        '-' => self.zoomTo(self.zoom / 1.5),
        '0' => self.zoomTo(1),
        else => {},
    };
    // Space presses a focused button.
    if (c.input.chars.len > 0 and c.input.chars[0] > ' ') {
        c.input.chars = "";
        c.changed = true;
    }
    return true;
}

fn zoomTo(self: *PictureViewer, zoom: f32) void {
    self.zoom = std.math.clamp(zoom, 1, max_zoom);
}

/// Where the picture is at the current zoom.
const Place = struct {
    /// The whole picture, which can be larger than the window.
    size: ui.Size,
    /// What is seen of it, in the window.
    seen: ui.Rect,
    /// The same as a part of the picture, 0 to 1.
    left: f32,
    top: f32,

    fn right(self: Place) f32 {
        return @min(1, self.left + self.seen.w / self.size.w);
    }
    fn bottom(self: Place) f32 {
        return @min(1, self.top + self.seen.h / self.size.h);
    }
    /// The point of the picture at `p` of the window.
    fn at(self: Place, p: ui.Point) ui.Point {
        return .{ .x = self.left + (p.x - self.seen.x) / self.size.w, .y = self.top + (p.y - self.seen.y) / self.size.h };
    }
};

fn place(self: *PictureViewer, picture: ui.Size, area: ui.Rect) Place {
    const whole = ImageCache.fittedBox(@trunc(picture.w), @trunc(picture.h), @max(1, area.w - 32), @max(1, area.h - 16));
    const size: ui.Size = .{ .w = whole.w * self.zoom, .h = whole.h * self.zoom };
    const seen: ui.Size = .{ .w = @min(size.w, area.w), .h = @min(size.h, area.h) };
    // No edge of the picture comes further in than it has to.
    const half: ui.Point = .{ .x = seen.w / size.w / 2, .y = seen.h / size.h / 2 };
    self.center = .{ .x = std.math.clamp(self.center.x, half.x, @max(half.x, 1 - half.x)), .y = std.math.clamp(self.center.y, half.y, @max(half.y, 1 - half.y)) };
    return .{
        .size = size,
        .seen = .{ .x = area.x + (area.w - seen.w) / 2, .y = area.y + (area.h - seen.h) / 2, .w = seen.w, .h = seen.h },
        .left = self.center.x - half.x,
        .top = self.center.y - half.y,
    };
}

/// Zooms so that the point of the picture under `p` stays there.
fn zoomAt(self: *PictureViewer, picture: ui.Size, area: ui.Rect, p: ui.Point, zoom: f32) void {
    const held = self.place(picture, area).at(p);
    self.zoomTo(zoom);
    const after = self.place(picture, area).at(p);
    self.center.x += held.x - after.x;
    self.center.y += held.y - after.y;
}

pub const Choice = enum { none, save, load };

/// Draws the viewer if it is open. `is_loading` is about the whole picture.
pub fn view(self: *PictureViewer, c: *ui.Context, sys: design.System, cache: *ImageCache, room: ?Text, is_loading: bool) Choice {
    const shown = self.shown orelse return .none;
    const whole = cache.sizeOf(c, shown.key);
    const key = if (whole != null) shown.key else shown.preview_key;
    const picture = whole orelse if (cache.sizeOf(c, key)) |small| ImageCache.wholeSize(small, shown.info) else null;
    if (picture == null or shown.room != roomKey(room)) {
        self.close(c);
        return .none;
    }
    const bytes = cache.get(key).?;
    const tk = sys.tokens;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    ui.key(c, "picture-viewer");
    const backdrop = ui.div(c).fixed().sizeFull().column().bg(tk.surface_lowest).layer(20).occlude();
    defer backdrop.end();

    const bar = ui.div(c).row().wFull().h(bar_height).px(12).itemsCenter().gap(8);
    ui.text(c, shown.label, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
    ui.spacer(c);
    var choice: Choice = .none;
    if (whole == null) {
        const words = if (cache.contains(shown.key)) sys.t("Cannot show this picture. Save it to open it elsewhere.") else if (is_loading) sys.t("Downloading…") else sys.t("Could not load the whole picture.");
        ui.text(c, words, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
        if (!is_loading and !cache.contains(shown.key) and ui.button(c, sys.t("Try again"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) choice = .load;
    }
    if (ui.button(c, sys.t("Zoom out"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true, .disabled = self.zoom <= 1 }).clicked) self.zoomTo(self.zoom / step);
    ui.text(c, c.print("{d:.0}%", .{self.zoom * 100}), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
    if (ui.button(c, sys.t("Zoom in"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true, .disabled = self.zoom >= max_zoom }).clicked) self.zoomTo(self.zoom * step);
    if (ui.button(c, sys.t("Save as…"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) choice = .save;
    const leave = design.iconButton(c, "picture-close", .close, false, sys, sys.t("Close (Escape)"));
    bar.end();

    const area: ui.Rect = .{ .x = 0, .y = bar_height, .w = c.size.w, .h = @max(1, c.size.h - bar_height) };
    const stage = ui.div(c).wFull().h(area.h).center().clip().wheel();
    const it = c.interact(stage.index, .{});
    c.wants_wheel = true;
    self.pointer(c, picture.?, area, it.hovered);
    const at = self.place(picture.?, area);
    // Each step costs a decoding of the whole picture, so there are few. Only what is in the window
    // costs memory, so the timeline does not get more expensive.
    const wanted = @max(at.size.w, at.size.h) * c.scale;
    ui.imageLimits(c, .{ .picture_side = for ([_]u32{ 1024, 1440, 2048 }) |side| {
        if (wanted <= @as(f32, @floatFromInt(side))) break side;
    } else 3072, .atlas_side = 4096 });
    _ = ui.image(c, .{ .key = key, .bytes = bytes, .box = .{ .w = at.seen.w, .h = at.seen.h }, .radius = 0, .part = .{ at.left, at.top, at.right(), at.bottom() } });
    stage.end();
    var beside = false;
    if (self.drag) |drag| if (!c.input.down) {
        self.drag = null;
        if (c.input.released and !drag.moved) {
            if (at.seen.contains(c.input.mouse)) {
                self.zoomAt(picture.?, area, c.input.mouse, if (self.zoom > 1) 1 else step);
            } else beside = true;
            c.changed = true;
        }
    };
    if (leave or beside) self.close(c);
    return choice;
}

fn pointer(self: *PictureViewer, c: *ui.Context, picture: ui.Size, area: ui.Rect, over: bool) void {
    const in = &c.input;
    if (over and (in.scroll.y != 0 or in.zoom != 1)) {
        self.zoomAt(picture, area, in.mouse, self.zoom * in.zoom * @exp(std.math.clamp(in.scroll.y, -200, 200) * 0.005));
        c.changed = true;
    }
    // The second press of a double click belongs to the first, which may have opened this.
    if (in.pressed and over and in.button == .left and in.click_count < 2) self.drag = .{ .from = in.mouse, .center = self.center };
    const drag = if (self.drag) |*drag| drag else return;
    c.wants_moves = true;
    const by: ui.Point = .{ .x = in.mouse.x - drag.from.x, .y = in.mouse.y - drag.from.y };
    if (@abs(by.x) > 3 or @abs(by.y) > 3) drag.moved = true;
    if (!drag.moved) return;
    const size = self.place(picture, area).size;
    const before = self.center;
    self.center = .{ .x = drag.center.x - by.x / size.w, .y = drag.center.y - by.y / size.h };
    _ = self.place(picture, area);
    if (!std.meta.eql(before, self.center)) c.changed = true;
}

/// A picture that opens the viewer with a click. Ended by the caller, who then asks `clicked`.
pub fn button(c: *ui.Context, sys: design.System, label: Text) ui.Div {
    const box = ui.div(c).rounded(design.radii.sm).control();
    ui.access.describe(c, box.index, .{ .role = .button, .label = sys.fmt(c, "Open picture {s}", .{label}) });
    return box;
}
