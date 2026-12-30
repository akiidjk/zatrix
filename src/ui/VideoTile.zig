//! One person or screen of a call: the picture with its shape kept, or the initial of the person while
//! there is none. What is off is said in words, not only in color. Rooms with many people use it too.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Controller = @import("../calls/Controller.zig");
const Text = []const u8;

pub const Options = struct {
    key: Text,
    /// Who or what it shows.
    label: Text,
    size: ui.Size,
    track: ?*const Controller.Track = null,
    initial: Text,
    muted: bool = false,
    camera_off: bool = false,
    is_screen: bool = false,
    /// Too small for words, so only the screen reader gets them.
    is_small: bool = false,
};

pub fn view(c: *ui.Context, sys: design.System, options: Options) void {
    const tk = sys.tokens;
    ui.key(c, options.key);
    const box = ui.div(c).column().size(options.size.w, options.size.h).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).clip();
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .image, .label = c.print("{s}{s}{s}{s}", .{
        options.label,
        if (options.is_screen) sys.t(", shared screen") else "",
        if (options.muted) sys.t(", microphone off") else "",
        if (options.camera_off) sys.t(", camera off") else "",
    }) });
    const stage = ui.div(c).absolute().offset(0, 0).size(options.size.w, options.size.h).center();
    // The last picture of a camera that is off says nothing.
    const lease = if (options.track) |track| if (options.camera_off) null else track.lease else null;
    if (lease) |frame| {
        const size = contain(@floatFromInt(frame.width), @floatFromInt(frame.height), options.size);
        ui.texture(c, .{ .width = .{ .px = size.w }, .height = .{ .px = size.h } }, .{ .width = frame.width, .height = frame.height, .bgra = frame.bgra, .stride = frame.stride }, .{ 0, 0, 1, 1 }, 1);
    } else {
        const side = @min(96, @min(options.size.w, options.size.h) * 0.6);
        const face = ui.div(c).size(side, side).roundedFull().bg(tk.surface_highest).center();
        ui.text(c, options.initial, .{ .size = @round(side * 0.4), .weight = .bold });
        face.end();
    }
    stage.end();
    if (options.is_small) return;
    ui.spacer(c);
    const line = ui.div(c).row().wFull().p(8).gap(6).itemsCenter().wrapRows(4);
    defer line.end();
    badge(c, sys, null, options.label);
    if (options.is_screen) badge(c, sys, .monitor, sys.t("Screen"));
    if (options.muted) badge(c, sys, .microphone_off, sys.t("Muted"));
    if (options.camera_off) badge(c, sys, .video_off, sys.t("Camera off"));
}

fn badge(c: *ui.Context, sys: design.System, kind: ?design.Icon, label: Text) void {
    const box = ui.div(c).row().maxW(220).px(7).py(3).gap(5).itemsCenter().rounded(design.radii.sm).bg(sys.tokens.surface_lowest).border(sys.tokens.outline_variant).borderW(1);
    defer box.end();
    if (kind) |found| design.icon(c, found, 12, sys.theme.text);
    ui.text(c, label, .{ .size = sys.size(.caption), .weight = .medium, .color = sys.theme.text, .truncate = .ellipsis });
}

/// The largest size of these proportions in `box`.
pub fn contain(w: f32, h: f32, box: ui.Size) ui.Size {
    const scale = @min(box.w / @max(w, 1), box.h / @max(h, 1));
    return .{ .w = @max(1, w * scale), .h = @max(1, h * scale) };
}
