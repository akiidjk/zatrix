//! Draws a sound or a video of the timeline. It keeps no playback state: that is in the snapshot of
//! the player, and what the user does comes back as an action.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const ImageCache = @import("ImageCache.zig");
const Player = @import("../MediaPlayer.zig");
const Text = []const u8;

pub const Action = union(enum) {
    none,
    /// Fetch the clip and play it.
    start,
    /// Give up loading it.
    stop,
    toggle,
    seek: u64,
    volume: f32,
    mute: bool,
    save,
    expand,
    /// Open the volume of the button with this ID, or close it.
    show_volume: ?u64,
};

pub const Result = struct {
    action: Action = .none,
    /// Whether any of it was in the window in the last frame.
    visible: bool = true,
};

/// Heights of the bars, 0 to 255.
pub const Waveform = [48]u8;

pub const Sound = struct {
    /// Tells the clips of a view apart.
    key: Text,
    label: Text,
    /// What the sender claims.
    duration_ms: ?u64 = null,
    waveform: ?Waveform = null,
    /// The controls take two lines.
    is_narrow: bool = false,
    can_save: bool = true,
};

pub const Video = struct {
    key: Text,
    label: Text,
    duration_ms: ?u64 = null,
    /// What the sender claims.
    width: ?u64 = null,
    height: ?u64 = null,
    /// The most room it takes.
    max: ui.Size,
    poster: ?Poster = null,
    /// The button whose volume is open.
    volume_at: ?u64 = null,

    pub const Poster = struct { key: Text, cache: *ImageCache };
};

const loudest = 1024;

/// The waveform of an `m.room.message` content of MSC1767 and MSC3246, as voice messages of MSC3245
/// have it. Null if it is missing or malformed. Goes through all of it, so keep the result.
pub fn parseWaveform(content: std.json.Value) ?Waveform {
    if (content != .object) return null;
    const audio = content.object.get("org.matrix.msc1767.audio") orelse return null;
    if (audio != .object) return null;
    const list = audio.object.get("waveform") orelse return null;
    if (list != .array or list.array.items.len == 0) return null;
    const samples = list.array.items;
    for (samples) |sample| if (sample != .integer) return null;
    var bars: Waveform = undefined;
    for (&bars, 0..) |*bar, i| {
        const from = i * samples.len / bars.len;
        const to = @max(from + 1, (i + 1) * samples.len / bars.len);
        var peak: i64 = 0;
        for (samples[from..to]) |sample| peak = @max(peak, sample.integer);
        bar.* = @intCast(@divTrunc(@min(peak, loudest) * 255, loudest));
    }
    return bars;
}

/// The same of heights up to 1024 that this app measured.
pub fn barsOf(samples: []const u16) Waveform {
    var bars: Waveform = undefined;
    for (&bars, 0..) |*bar, i| {
        const from = i * samples.len / bars.len;
        const to = @max(from + 1, (i + 1) * samples.len / bars.len);
        bar.* = @intCast(@as(u32, std.mem.max(u16, samples[from..to])) * 255 / loudest);
    }
    return bars;
}

/// The box that a video keeps from the first frame on, whatever its sender claims.
pub fn reservedBox(width: ?u64, height: ?u64, max: ui.Size) ui.Size {
    const fitted = ImageCache.fittedBox(width, height, max.w, max.h);
    // Room for the picture of an extreme shape to be seen, and for a button on it.
    return .{ .w = @max(fitted.w, @min(200, max.w)), .h = @max(fitted.h, @min(112, max.h)) };
}

pub fn sound(c: *ui.Context, sys: design.System, clip: Player.Snapshot, info: Sound) Result {
    ui.key(c, info.key);
    const card = ui.div(c).column().wFull().maxW(420).p(10).gap(6).rounded(sys.radius).bg(sys.tokens.surface).border(sys.tokens.outline_variant).borderW(1);
    defer card.end();
    var result: Result = .{ .visible = isVisible(c, card.id()) };
    ui.text(c, info.label, .{ .size = sys.size(.label), .line_height = 16, .weight = .medium, .truncate = .ellipsis });
    controls(c, sys, clip, info.duration_ms, info.waveform, if (info.is_narrow) .narrow else .wide, null, info.can_save, &result.action);
    if (clip.next_frame_s) |seconds| c.frameIn(seconds);
    return result;
}

pub fn video(c: *ui.Context, sys: design.System, clip: Player.Snapshot, info: Video) Result {
    ui.key(c, info.key);
    const box = reservedBox(info.width, info.height, info.max);
    const card = ui.div(c).column().w(@max(box.w, @min(360, info.max.w))).gap(6);
    defer card.end();
    var result: Result = .{ .visible = isVisible(c, card.id()) };
    const has_picture = clip.frame != null or info.poster != null;
    const stage = ui.div(c).size(box.w, box.h).rounded(sys.radius).bg(if (has_picture) .{ .r = 0, .g = 0, .b = 0 } else sys.tokens.surface_high).center().clip();
    ui.access.describe(c, stage.index, .{ .role = .group, .label = sys.fmt(c, "Video {s}", .{info.label}) });
    if (clip.frame) |frame| texture(c, frame, box) else if (info.poster) |poster| if (poster.cache.sizeOf(c, poster.key)) |picture| {
        _ = poster.cache.draw(c, poster.key, .{ .box = within(picture.w, picture.h, box), .radius = 0, .in_view = result.visible });
    };
    stage.end();
    controls(c, sys, clip, info.duration_ms, null, .video, info.volume_at, true, &result.action);
    if (clip.next_frame_s) |seconds| c.frameIn(seconds);
    return result;
}

/// How much higher than its picture a video is, in every state.
pub const under_video = 70;

/// The same clip over the whole window. `expand` ends that. Sets `room` to what its picture has.
pub fn fullWindow(c: *ui.Context, sys: design.System, clip: Player.Snapshot, label: Text, volume_at: ?u64, room: *ui.Size) Action {
    const bar_height = 48;
    const controls_height = 62;
    var action: Action = .none;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    ui.key(c, "video-viewer");
    const backdrop = ui.div(c).fixed().sizeFull().column().bg(sys.tokens.surface_lowest).layer(20).occlude();
    defer backdrop.end();
    const bar = ui.div(c).row().wFull().h(bar_height).px(12).itemsCenter().gap(8);
    ui.text(c, label, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
    ui.spacer(c);
    if (button(c, sys, "close", .close, sys.t("Close (Escape)"))) action = .expand;
    bar.end();
    room.* = .{ .w = @max(1, c.size.w), .h = @max(1, c.size.h - bar_height - controls_height) };
    const stage = ui.div(c).size(room.w, room.h).center().clip();
    ui.access.describe(c, stage.index, .{ .role = .group, .label = sys.fmt(c, "Video {s}", .{label}) });
    if (clip.frame) |frame| texture(c, frame, room.*);
    stage.end();
    const below = ui.div(c).column().wFull().h(controls_height).px(12).justifyCenter();
    controls(c, sys, clip, null, null, .window, volume_at, true, &action);
    below.end();
    if (clip.next_frame_s) |seconds| c.frameIn(seconds);
    return action;
}

fn texture(c: *ui.Context, frame: Player.Shown, box: ui.Size) void {
    const size = within(@floatFromInt(frame.width), @floatFromInt(frame.height), box);
    ui.texture(c, .{ .width = .{ .px = size.w }, .height = .{ .px = size.h } }, .{ .width = frame.width, .height = frame.height, .bgra = frame.bgra }, .{ 0, 0, 1, 1 }, 1);
}

/// The largest box of these proportions in `box`.
fn within(w: f32, h: f32, box: ui.Size) ui.Size {
    const scale = @min(box.w / @max(w, 1), box.h / @max(h, 1));
    return .{ .w = @max(1, w * scale), .h = @max(1, h * scale) };
}

/// The same after the layout, when the box is there with what is around it.
pub fn isInView(c: *ui.Context, id: u64) bool {
    var seen = (c.rects.get(id) orelse return false).intersect(.{ .w = c.size.w, .h = c.size.h });
    var index = for (c.nodes.items) |node| {
        if (node.id == id) break node.parent;
    } else return false;
    while (index < c.nodes.items.len) {
        const box = c.nodes.items[index];
        if (box.style.clip or box.style.scroll or box.style.scroll_x) if (c.rects.get(box.id)) |rect| {
            seen = seen.intersect(rect);
        };
        index = box.parent;
    }
    return seen.w > 0 and seen.h > 0;
}

pub fn isVisible(c: *ui.Context, id: u64) bool {
    var seen = (c.rects.get(id) orelse return true).intersect(.{ .w = c.size.w, .h = c.size.h });
    for (c.stack.items) |index| {
        const box = c.nodes.items[index];
        if (!box.style.clip and !box.style.scroll and !box.style.scroll_x) continue;
        if (c.rects.get(box.id)) |rect| seen = seen.intersect(rect);
    }
    return seen.w > 0 and seen.h > 0;
}

/// Their height follows from `kind` and from whether the clip can play, not from the font.
fn controls(c: *ui.Context, sys: design.System, clip: Player.Snapshot, claimed_ms: ?u64, waveform: ?Waveform, kind: enum { wide, narrow, video, window }, volume_at: ?u64, can_save: bool, action: *Action) void {
    const muted_text = sys.tokens.on_surface_variant;
    const broken = clip.state == .unsupported or clip.state == .failed;
    const reason = if (clip.state == .unsupported) sys.t("This format cannot be played here. Save it to open it in another app.") else sys.t("Could not play this file.");
    const reason_style: ui.TextStyle = .{ .size = sys.size(.label), .line_height = 16, .color = muted_text, .wrap = true, .max_lines = 3 };
    const has_one_line = kind == .wide or kind == .window;
    if (broken and !has_one_line) {
        const box = line(c, 3 * 16);
        ui.text(c, reason, reason_style);
        box.end();
    }
    // With a reason it fills the height that `Playback` keeps.
    var row = line(c, if (broken and has_one_line) 50 else 28);
    defer row.end();
    if (clip.state != .unsupported) {
        const pressed: Action = switch (clip.state) {
            .idle, .failed => .start,
            .loading => .stop,
            else => .toggle,
        };
        const label = switch (clip.state) {
            .loading => sys.t("Stop loading"),
            .playing => sys.t("Pause"),
            .ended => sys.t("Play again"),
            .failed => sys.t("Try again"),
            else => sys.t("Play"),
        };
        if (button(c, sys, "play", switch (clip.state) {
            .loading => .stop,
            .playing => .pause,
            else => .play,
        }, label)) action.* = pressed;
    }
    if (broken) {
        if (has_one_line) ui.text(c, reason, reason_style);
    } else {
        const plausible = if (claimed_ms) |ms| if (ms == 0 or ms > Player.max_duration_ms) null else ms else null;
        const total = clip.duration_ms orelse plausible;
        const at = if (total) |ms| @min(clip.position_ms, ms) else clip.position_ms;
        const movable = switch (clip.state) {
            .ready, .playing, .paused, .ended => total != null,
            else => false,
        };
        const length: f32 = @floatFromInt(total orelse 1);
        const time = c.print("{s} / {s}", .{ formatTime(c, at), if (total) |ms| formatTime(c, ms) else "--:--" });
        if (slider(c, sys, .{
            .key = "seek",
            .label = sys.t("Position"),
            .text = time,
            .value = if (total == null) 0 else @as(f32, @floatFromInt(at)) / length,
            .step = @min(1, 5000 / length),
            .enabled = movable,
            .waveform = waveform,
        })) |part| action.* = .{ .seek = @intFromFloat(part * length) };
        if (kind == .video) {
            uprightVolume(c, sys, clip, volume_at, action);
            if (button(c, sys, "expand", .expand, sys.t("Expand video"))) action.* = .expand;
            row.end();
            row = line(c, 28);
        }
        ui.text(c, if (clip.state == .loading) sys.t("Loading…") else time, .{ .size = sys.size(.caption), .line_height = 14, .color = muted_text, .truncate = .ellipsis });
        switch (kind) {
            .video => ui.spacer(c),
            .window => uprightVolume(c, sys, clip, volume_at, action),
            .wide, .narrow => {
                if (kind == .narrow) {
                    row.end();
                    row = line(c, 28);
                }
                muteButton(c, sys, clip, action);
                volumeSlider(c, sys, clip, .{ .width = 48 }, action);
            },
        }
    }
    if (can_save and button(c, sys, "player-save", .download, sys.t("Save as…"))) action.* = .save;
}

fn muteButton(c: *ui.Context, sys: design.System, clip: Player.Snapshot, action: *Action) void {
    if (button(c, sys, "mute", if (clip.muted) .muted else .volume, if (clip.muted) sys.t("Unmute") else sys.t("Mute"))) action.* = .{ .mute = !clip.muted };
}

fn volumeSlider(c: *ui.Context, sys: design.System, clip: Player.Snapshot, shape: struct { label: Text = "Volume", width: ?f32 = null, height: ?f32 = null }, action: *Action) void {
    if (slider(c, sys, .{
        .key = "volume",
        .label = shape.label,
        .text = c.print("{d:.0}%", .{clip.volume * 100}),
        .value = clip.volume,
        .step = 0.1,
        .width = shape.width,
        .height = shape.height,
    })) |volume| action.* = .{ .volume = volume };
}

/// A button that opens the volume over it.
fn uprightVolume(c: *ui.Context, sys: design.System, clip: Player.Snapshot, volume_at: ?u64, action: *Action) void {
    const track = 96;
    const w = 40;
    const h = 8 + track + 4 + 28 + 6;
    ui.key(c, "volume-button");
    const box = iconBox(c, sys, if (clip.muted or clip.volume == 0) .muted else .volume, sys.t("Volume"));
    const id = box.id();
    const it = c.interact(box.index, .{ .focusable = true });
    box.end();
    if (volume_at != id) {
        if (it.clicked) {
            c.changed = true;
            action.* = .{ .show_volume = id };
        }
        return;
    }
    const anchor = c.rects.get(id) orelse return;
    if (!isVisible(c, id)) {
        c.changed = true;
        action.* = .{ .show_volume = null };
        return;
    }
    const pop = design.popover(c, sys, "volume-popover", .{ .x = anchor.x + (anchor.w - w) / 2, .y = anchor.y, .w = w, .h = anchor.h }, w, h);
    defer pop.end();
    // Over a video that fills the window too.
    _ = pop.backdrop.layer(21);
    _ = pop.panel.layer(21).h(h).pt(8).itemsCenter().gap(4);
    const first = c.focusable_ids.items.len;
    volumeSlider(c, sys, clip, .{ .label = sys.t("Volume level"), .height = track }, action);
    muteButton(c, sys, clip, action);
    const inside = c.focusable_ids.items[first..];
    // From the button that opened it. Shift+Tab leads back there.
    const is_new = inside.len > 0 and !c.wasFocusable(inside[0]);
    if (c.focus == id and is_new) c.focusId(inside[0]);
    // Tab leads out of it.
    if (pop.beside or c.focus != 0 and std.mem.findScalar(u64, inside, c.focus) == null) {
        c.changed = true;
        action.* = .{ .show_volume = null };
    }
}

fn line(c: *ui.Context, h: f32) ui.Div {
    return ui.div(c).row().wFull().h(h).itemsCenter().gap(8);
}

fn formatTime(c: *ui.Context, ms: u64) Text {
    return c.print("{d:0>2}:{d:0>2}", .{ ms / 60_000, ms / 1000 % 60 });
}

const Glyph = enum {
    play,
    pause,
    stop,
    volume,
    muted,
    expand,
    close,
    download,

    fn svg(self: Glyph) Text {
        return switch (self) {
            inline else => |tag| "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++ switch (tag) {
                .play => "<polygon points=\"7 4 20 12 7 20\" fill=\"currentColor\"/>",
                .pause => "<line x1=\"8\" y1=\"5\" x2=\"8\" y2=\"19\"/><line x1=\"16\" y1=\"5\" x2=\"16\" y2=\"19\"/>",
                .stop => "<rect x=\"6\" y=\"6\" width=\"12\" height=\"12\" rx=\"1\"/>",
                .volume => "<polygon points=\"4 9 8 9 13 5 13 19 8 15 4 15\"/><path d=\"M17 9a4 4 0 0 1 0 6\"/>",
                .muted => "<polygon points=\"4 9 8 9 13 5 13 19 8 15 4 15\"/><line x1=\"17\" y1=\"9\" x2=\"22\" y2=\"15\"/><line x1=\"22\" y1=\"9\" x2=\"17\" y2=\"15\"/>",
                .close => "<line x1=\"6\" y1=\"6\" x2=\"18\" y2=\"18\"/><line x1=\"18\" y1=\"6\" x2=\"6\" y2=\"18\"/>",
                .download => "<line x1=\"12\" y1=\"4\" x2=\"12\" y2=\"15\"/><polyline points=\"7 10.500 12 15.500 17 10.500\"/><path d=\"M4 16v4h16v-4\"/>",
                .expand => "<polyline points=\"14 4 20 4 20 10\"/><polyline points=\"10 20 4 20 4 14\"/><line x1=\"20\" y1=\"4\" x2=\"14\" y2=\"10\"/><line x1=\"4\" y1=\"20\" x2=\"10\" y2=\"14\"/>",
            } ++ "</svg>",
        };
    }
};

fn button(c: *ui.Context, sys: design.System, key: Text, glyph: Glyph, label: Text) bool {
    ui.key(c, key);
    const box = iconBox(c, sys, glyph, label);
    defer box.end();
    const it = c.interact(box.index, .{ .focusable = true });
    if (it.clicked) c.changed = true;
    return it.clicked;
}

fn iconBox(c: *ui.Context, sys: design.System, glyph: Glyph, label: Text) ui.Div {
    const box = ui.div(c).size(28, 28).rounded(sys.radius).center().hover(sys.tokens.surface_high).control().tooltip(label, .{});
    ui.access.describe(c, box.index, .{ .role = .button, .label = label });
    _ = ui.svg(c, .{ .key = @tagName(glyph), .bytes = glyph.svg(), .size = 16, .color = sys.theme.text });
    return box;
}

const Slider = struct {
    key: Text,
    label: Text,
    /// The value as a screen reader says it.
    text: Text,
    /// 0 to 1.
    value: f32,
    /// What an arrow key moves.
    step: f32,
    enabled: bool = true,
    /// Null takes what is left.
    width: ?f32 = null,
    /// Upright, and this high.
    height: ?f32 = null,
    waveform: ?Waveform = null,
};

/// The new value, if the user moves it. Unlike the one of NanoUI it takes the keyboard.
fn slider(c: *ui.Context, sys: design.System, opts: Slider) ?f32 {
    const knob = 12;
    ui.key(c, opts.key);
    var box = if (opts.height) |h| ui.div(c).column().size(24, h) else ui.div(c).row().h(24);
    box = box.itemsCenter();
    if (opts.height == null) box = if (opts.width) |w| box.w(w) else box.grow().minW(40);
    if (opts.waveform != null) box = box.gap(1);
    defer box.end();
    c.adjustable(box.index, .{ .label = opts.label, .value = opts.text, .enabled = opts.enabled });
    const value = std.math.clamp(opts.value, 0, 1);
    var moved: ?f32 = null;
    var is_marked = false;
    if (opts.enabled) {
        const it = c.interact(box.index, .{ .focusable = true });
        // It shows that it has the keyboard on its knob, and not with a box around it.
        c.node(box.index).style.border = null;
        is_marked = it.focus_visible;
        if (it.focused) if (takeArrow(c)) |arrow| {
            moved = switch (arrow) {
                .back => value - opts.step,
                .forward => value + opts.step,
                .start => 0,
                .end => 1,
            };
        };
        if (it.a11y_step != 0) moved = value + @as(f32, @floatFromInt(it.a11y_step)) * opts.step;
        if (it.pressed) if (it.rect) |rect| {
            c.wants_moves = true;
            // The middle of the knob follows the pointer.
            const margin: f32 = if (opts.waveform == null) knob / 2.0 else 0;
            moved = if (opts.height != null)
                (rect.y + rect.h - margin - c.input.mouse.y) / @max(1, rect.h - 2 * margin)
            else
                (c.input.mouse.x - rect.x - margin) / @max(1, rect.w - 2 * margin);
        };
    }
    const played = sys.theme.accent;
    const rest = sys.tokens.outline_variant;
    if (opts.waveform) |bars| {
        const at = @min(bars.len - 1, @as(usize, @intFromFloat(value * bars.len)));
        for (bars, 0..) |bar, i| {
            const done = @as(f32, @floatFromInt(i)) < value * bars.len;
            const is_mark = is_marked and i == at;
            ui.div(c).grow().h(if (is_mark) 24 else 2 + @as(f32, @floatFromInt(bar)) / 255 * 20).rounded(1).bg(if (is_mark) sys.theme.text else if (done) played else rest).end();
        }
    } else {
        const parts: [2]struct { f32, ui.Color } = if (opts.height != null) .{ .{ 1 - value, rest }, .{ value, played } } else .{ .{ value, played }, .{ 1 - value, rest } };
        for (parts, 0..) |part, i| {
            if (i == 1) {
                const slot = ui.div(c).size(knob, knob).center();
                const size: f32 = if (is_marked) knob else 8;
                ui.div(c).size(size, size).rounded(size / 2).bg(if (!opts.enabled) rest else if (is_marked) sys.theme.text else played).end();
                slot.end();
            }
            var bar: ui.Style = .{ .grow = part[0], .radius = 2, .background = part[1] };
            if (opts.height != null) bar.width = .{ .px = 4 } else bar.height = .{ .px = 4 };
            _ = c.leaf(bar, .none, null);
        }
    }
    const next = std.math.clamp(moved orelse return null, 0, 1);
    if (next == value) return null;
    c.changed = true;
    return next;
}

const Arrow = enum { back, forward, start, end };

fn takeArrow(c: *ui.Context) ?Arrow {
    if (c.input.shift or c.input.alt or c.input.ctrl or c.input.cmd) return null;
    const arrow: Arrow = found: {
        if (c.input.key) |key| switch (key) {
            .left, .down => break :found .back,
            .right, .up => break :found .forward,
            .home => break :found .start,
            .end => break :found .end,
            else => {},
        };
        // As macOS has them.
        for (c.input.ops) |op| if (op == .command) switch (op.command) {
            .move_left, .move_down => break :found .back,
            .move_right, .move_up => break :found .forward,
            else => {},
        };
        return null;
    };
    c.input.key = null;
    c.input.ops = &.{};
    return arrow;
}

/// Shows one clip and remembers what the user did.
const Stage = struct {
    clip: Player.Snapshot = .{},
    sound: ?Sound = .{ .key = "a", .label = i18n.mark("Voice message") },
    video: Video = .{ .key = "v", .label = "clip.mp4", .max = .{ .w = 400, .h = 300 } },
    above: f32 = 0,
    /// Height of the list that scrolls.
    list: f32 = 500,
    result: Result = .{},
    last: Action = .none,

    fn view(self: *Stage, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        const list = ui.div(c).column().wFull().h(self.list).scrollY();
        defer list.end();
        ui.div(c).wFull().h(self.above).end();
        const sys = design.presets[0];
        self.result = if (self.sound) |info| sound(c, sys, self.clip, info) else video(c, sys, self.clip, self.video);
        switch (self.result.action) {
            .none => return,
            .show_volume => |id| self.video.volume_at = id,
            else => {},
        }
        self.last = self.result.action;
    }

    fn open(self: *Stage, tester: *ui.Tester) !void {
        try tester.init(std.testing.allocator, .init(self, view), .{ .width = 600, .height = 500 });
        tester.settle(0.2);
    }
};

/// The element with this name, as a screen reader finds it.
fn find(tester: *ui.Tester, label: Text) !ui.access.Element {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var all: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&tester.ctx, arena.allocator(), &all);
    for (all.items) |element| if (std.mem.eql(u8, element.label, label)) {
        var found = element;
        found.label = "";
        found.value = "";
        return found;
    };
    return error.ElementNotFound;
}

fn press(tester: *ui.Tester, label: Text) !void {
    const rect = (try find(tester, label)).rect;
    tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
}

test "the main button follows the state of the clip" {
    var stage: Stage = .{};
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    for ([_]struct { Player.State, Text, Action }{
        .{ .idle, "Play", .start },
        .{ .loading, "Stop loading", .stop },
        .{ .ready, "Play", .toggle },
        .{ .playing, "Pause", .toggle },
        .{ .paused, "Play", .toggle },
        .{ .ended, "Play again", .toggle },
        .{ .failed, "Try again", .start },
    }) |case| {
        stage.clip.state = case[0];
        stage.last = .none;
        tester.settle(0.2);
        try press(&tester, case[1]);
        try std.testing.expectEqualDeep(case[2], stage.last);
    }
}

test "a clip that cannot be decoded can only be saved" {
    var stage: Stage = .{ .clip = .{ .state = .unsupported } };
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    for ([_]bool{ true, false }) |is_sound| {
        if (!is_sound) stage.sound = null;
        stage.last = .none;
        tester.settle(0.2);
        try std.testing.expect(tester.containsText("cannot be played here"));
        for ([_]Text{ "Play", "Position", "Volume", "Expand video" }) |label| {
            try std.testing.expectError(error.ElementNotFound, find(&tester, label));
        }
        try press(&tester, "Save as…");
        try std.testing.expectEqual(Action.save, stage.last);
    }
}

test "the position moves with the mouse, the arrow keys and a screen reader" {
    var stage: Stage = .{ .clip = .{ .state = .playing, .position_ms = 30_000, .duration_ms = 100_000 } };
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    try std.testing.expect(tester.hasText("00:30 / 01:40"));
    const bar = try find(&tester, "Position");
    try std.testing.expect(bar.adjustable);
    tester.click(bar.rect.x + bar.rect.w / 2, bar.rect.y + 5);
    try std.testing.expectApproxEqAbs(50_000, @as(f32, @floatFromInt(stage.last.seek)), 500);
    // The click also gave it the keyboard.
    inline for (.{ .{ .right, 35_000 }, .{ .left, 25_000 }, .{ .home, 0 }, .{ .end, 100_000 } }) |case| {
        tester.key(case[0]);
        try std.testing.expectApproxEqAbs(case[1], @as(f32, @floatFromInt(stage.last.seek)), 5);
    }
    tester.ctx.a11yStep(bar.id, 1);
    tester.frame();
    try std.testing.expectApproxEqAbs(35_000, @as(f32, @floatFromInt(stage.last.seek)), 5);

    // Without a known length there is nowhere to go.
    stage.clip.duration_ms = null;
    stage.last = .none;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("00:30 / --:--"));
    tester.click(bar.rect.x + bar.rect.w / 2, bar.rect.y + 5);
    try std.testing.expectEqual(Action.none, stage.last);
}

test "every control has a name and can be reached with Tab" {
    var stage: Stage = .{ .sound = null, .clip = .{ .state = .playing, .duration_ms = 1000, .volume = 0.5 } };
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    for ([_]Text{ "Pause", "Position", "Volume", "Expand video", "Save as…" }) |label| {
        const element = try find(&tester, label);
        try std.testing.expect(tester.ctx.wasFocusable(element.id));
    }
    tester.ctx.focusId((try find(&tester, "Pause")).id);
    tester.key(.enter);
    try std.testing.expectEqual(Action.toggle, stage.last);
    try press(&tester, "Expand video");
    try std.testing.expectEqual(Action.expand, stage.last);
    stage.sound = .{ .key = "a", .label = "Voice message" };
    tester.settle(0.2);
    for ([_]Text{ "Pause", "Position", "Mute", "Volume", "Save as…" }) |label| {
        try std.testing.expect(tester.ctx.wasFocusable((try find(&tester, label)).id));
    }
    try press(&tester, "Mute");
    try std.testing.expect(stage.last.mute);
    tester.ctx.focusId((try find(&tester, "Volume")).id);
    tester.key(.right);
    try std.testing.expectApproxEqAbs(0.6, stage.last.volume, 0.001);
}

test "the volume of a video stands upright over its button, after the position" {
    var stage: Stage = .{ .sound = null, .clip = .{ .state = .playing, .duration_ms = 1000, .volume = 0.5 } };
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    const opener = try find(&tester, "Volume");
    const position = (try find(&tester, "Position")).rect;
    try std.testing.expect(opener.rect.x >= position.x + position.w and opener.rect.y < position.y + position.h);
    try std.testing.expectError(error.ElementNotFound, find(&tester, "Volume level"));
    const save = (try find(&tester, "Save as…")).rect;

    tester.ctx.focusId(opener.id);
    tester.key(.enter);
    tester.settle(0.2);
    // It has the keyboard, and moves nothing.
    const level = try find(&tester, "Volume level");
    try std.testing.expect(level.adjustable and level.rect.h > 2 * level.rect.w);
    try std.testing.expectEqual(level.id, tester.ctx.focus);
    try std.testing.expectEqual(save, (try find(&tester, "Save as…")).rect);
    tester.ctx.input.shift = true;
    tester.key(.tab);
    tester.ctx.input.shift = false;
    tester.settle(0.2);
    try std.testing.expectError(error.ElementNotFound, find(&tester, "Volume level"));
    try std.testing.expectEqual(opener.id, tester.ctx.focus);
    tester.key(.enter);
    tester.settle(0.2);
    tester.key(.up);
    try std.testing.expectApproxEqAbs(0.6, stage.last.volume, 0.001);
    tester.click(level.rect.x + level.rect.w / 2, level.rect.y + level.rect.h * 0.25);
    try std.testing.expectApproxEqAbs(0.75, stage.last.volume, 0.05);
    try press(&tester, "Mute");
    try std.testing.expect(stage.last.mute);
    // A click beside it closes it.
    tester.click(2, 2);
    tester.settle(0.2);
    try std.testing.expectError(error.ElementNotFound, find(&tester, "Volume level"));
}

test "a button that its list scrolled away is not in view" {
    var stage: Stage = .{ .sound = null, .list = 400 };
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    const id = (try find(&tester, "Volume")).id;
    try std.testing.expect(isInView(&tester.ctx, id));
    // Still in the window, but below the end of the list.
    stage.list = 100;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.ctx.rects.get(id).?.y < 500);
    try std.testing.expect(!isInView(&tester.ctx, id));
}

test "a control that was clicked has no box around it" {
    var stage: Stage = .{ .clip = .{ .state = .playing, .duration_ms = 1000 } };
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    tester.ctx.focus_ring = .{ .color = design.presets[0].theme.text };
    for ([_]Text{ "Volume", "Position", "Mute" }) |label| {
        try press(&tester, label);
        tester.settle(0.2);
        try std.testing.expectEqual((try find(&tester, label)).id, tester.ctx.focus);
        try std.testing.expectEqual(0, borderOf(&tester, tester.ctx.focus));
    }
    // With the keyboard, a slider shows it by itself and a button has the ring.
    tester.ctx.focusId((try find(&tester, "Volume")).id);
    tester.key(.left);
    tester.settle(0.2);
    try std.testing.expect(tester.ctx.focus_indicated);
    try std.testing.expectEqual(0, borderOf(&tester, tester.ctx.focus));
    tester.ctx.focusId((try find(&tester, "Mute")).id);
    tester.settle(0.2);
    try std.testing.expect(borderOf(&tester, tester.ctx.focus) > 0);
}

fn borderOf(tester: *ui.Tester, id: u64) f32 {
    return for (tester.ctx.nodes.items) |node| {
        if (node.id == id) break if (node.style.border == null) 0 else node.style.border_width;
    } else 0;
}

test "a video keeps its box whatever its sender claims" {
    const huge = std.math.maxInt(u64);
    const max: ui.Size = .{ .w = 400, .h = 300 };
    try std.testing.expectEqual(ui.Size{ .w = 400, .h = 225 }, reservedBox(1920, 1080, max));
    for ([_][2]?u64{ .{ 0, 0 }, .{ null, null }, .{ 0, 100 }, .{ huge, huge }, .{ huge, 1 }, .{ 1, huge }, .{ 1, 1 } }) |claimed| {
        const box = reservedBox(claimed[0], claimed[1], max);
        try std.testing.expect(box.w >= 200 and box.w <= max.w and box.h >= 112 and box.h <= max.h);
        try std.testing.expectEqual(box, reservedBox(claimed[0], claimed[1], max));
    }
    try std.testing.expectEqual(ui.Size{ .w = 90, .h = 50 }, reservedBox(1, 1, .{ .w = 90, .h = 50 }));
}

test "the controls of a narrow video stay inside its room" {
    var stage: Stage = .{ .sound = null, .clip = .{ .state = .playing, .duration_ms = 1000 } };
    stage.video.width = 1080;
    stage.video.height = 1920;
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    for ([_]f32{ 200, 320 }) |room| {
        stage.video.max = .{ .w = room, .h = 220 };
        tester.settle(0.2);
        for ([_]Text{ "Pause", "Position", "Volume", "Expand video", "Save as…" }) |label| {
            const rect = (try find(&tester, label)).rect;
            try std.testing.expect(rect.w >= 28 and rect.x >= 0 and rect.x + rect.w <= room);
        }
    }
}

test "a decoded frame is drawn into the reserved box, which it does not change" {
    const pixels: [4 * 2 * 4]u8 = @splat(255);
    var stage: Stage = .{ .sound = null };
    stage.video.width = 1920;
    stage.video.height = 1080;
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    const before = (try find(&tester, "Video clip.mp4")).rect;
    try std.testing.expectEqual(0, tester.ctx.textures.items.len);
    stage.clip = .{ .state = .playing, .frame = .{ .width = 4, .height = 2, .bgra = &pixels }, .next_frame_s = 0.04 };
    tester.settle(0.2);
    try std.testing.expectEqual(before, (try find(&tester, "Video clip.mp4")).rect);
    try std.testing.expectEqual(1, tester.ctx.textures.items.len);
    try std.testing.expectEqual(@as(?f32, 0.04), tester.ctx.frame_in);
    const shown = try tester.render(std.testing.allocator);
    defer shown.deinit(std.testing.allocator);
    const x: usize = @intFromFloat((before.x + before.w / 2) * tester.scale);
    const y: usize = @intFromFloat((before.y + before.h / 2) * tester.scale);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, shown.bytes[(y * shown.width + x) * 4 ..][0..4].*);
}

test "a clip knows when it was scrolled out of the window" {
    var stage: Stage = .{};
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    tester.frame();
    try std.testing.expect(stage.result.visible);
    // Below the window, and in it but behind what is below the list.
    for ([_][2]f32{ .{ 5000, 500 }, .{ 300, 200 } }) |place| {
        stage.above = place[0];
        stage.list = place[1];
        tester.settle(0.2);
        tester.frame();
        try std.testing.expect(!stage.result.visible);
    }
}

test "waveforms are read from voice messages and hostile ones are ignored" {
    const Case = struct { json: Text, ok: bool };
    for ([_]Case{
        .{ .json = "{\"org.matrix.msc1767.audio\":{\"duration\":5,\"waveform\":[0,512,1024]}}", .ok = true },
        .{ .json = "{\"org.matrix.msc1767.audio\":{\"waveform\":[-9223372036854775808,9223372036854775807]}}", .ok = true },
        .{ .json = "{\"org.matrix.msc1767.audio\":{\"waveform\":[]}}", .ok = false },
        .{ .json = "{\"org.matrix.msc1767.audio\":{\"waveform\":[1,\"2\"]}}", .ok = false },
        .{ .json = "{\"org.matrix.msc1767.audio\":{\"waveform\":[1,1e99]}}", .ok = false },
        .{ .json = "{\"org.matrix.msc1767.audio\":{\"waveform\":[99999999999999999999999]}}", .ok = false },
        .{ .json = "{\"org.matrix.msc1767.audio\":{\"waveform\":7}}", .ok = false },
        .{ .json = "{\"org.matrix.msc1767.audio\":[]}", .ok = false },
        .{ .json = "{}", .ok = false },
        .{ .json = "null", .ok = false },
    }) |case| {
        const doc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer doc.deinit();
        const bars = parseWaveform(doc.value);
        try std.testing.expectEqual(case.ok, bars != null);
        if (bars) |found| {
            try std.testing.expectEqual(0, found[0]);
            try std.testing.expectEqual(255, found[found.len - 1]);
        }
    }
    // More samples than bars keep their peaks.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena.allocator(), "{\"org.matrix.msc1767.audio\":{\"waveform\":[1024");
    for (0..9999) |_| try text.appendSlice(arena.allocator(), ",0");
    try text.appendSlice(arena.allocator(), "]}}");
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text.items, .{});
    const bars = parseWaveform(doc).?;
    try std.testing.expectEqual(255, bars[0]);
    try std.testing.expectEqual(0, bars[1]);

    var stage: Stage = .{ .clip = .{ .state = .playing, .duration_ms = 1000 } };
    stage.sound.?.waveform = bars;
    stage.sound.?.duration_ms = std.math.maxInt(u64);
    var tester: ui.Tester = undefined;
    try stage.open(&tester);
    defer tester.deinit();
    try std.testing.expect(tester.hasText("00:00 / 00:01"));
    stage.clip = .{};
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("00:00 / --:--"));
}
