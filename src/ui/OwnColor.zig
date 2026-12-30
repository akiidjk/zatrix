//! A color of the user's own, for the accent, the colors of a theme and those of roles.
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
pub const Picker = nanoui.kit.ColorPicker;

/// Draws the picker for `color`. Whether it changed it.
pub fn view(c: *ui.Context, sys: design.System, picker: *Picker, color: *u24) bool {
    var chosen: ui.Color = .hex(color.*);
    if (!picker.view(c, &chosen, .{ .width = @min(320, c.size.w - 96), .labels = .{
        .saturation = sys.t("Saturation"),
        .brightness = sys.t("Brightness"),
        .hue = sys.t("Hue"),
        .hex = sys.t("Hex color"),
        .invalid = sys.t("Write it like #2F6 or #2F6FED."),
        .swatches = sys.t("Colors"),
        .recent = sys.t("Recent colors"),
    } })) return false;
    color.* = nanoui.kit.color_picker.toHex(chosen);
    return true;
}

/// The chip that opens the picker, after those of the ready-made colors. `color` is the own one, if
/// that is chosen.
pub fn chip(c: *ui.Context, sys: design.System, color: ?u24, is_open: bool) bool {
    const tk = sys.tokens;
    ui.key(c, "own-color");
    const box = ui.div(c).row().px(10).py(6).gap(6).itemsCenter().rounded(sys.radius).bg(if (color != null) tk.surface_high else tk.surface_low).border(if (color != null) tk.outline else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
    if (color) |rgb| {
        design.icon(c, .check_circle, 12, sys.theme.text);
        ui.div(c).size(12, 12).roundedFull().bg(.hex(rgb)).border(tk.outline_variant).borderW(1).end();
    }
    ui.text(c, sys.t("Own color"), .{ .size = sys.size(.label), .weight = if (color != null) .semibold else .medium });
    design.icon(c, if (is_open) .chevron_up else .chevron_down, 12, tk.on_surface_variant);
    box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = sys.t("Own color"), .selected = color != null });
    const clicked = c.interact(box.index, .{ .focusable = true }).clicked;
    if (clicked) c.changed = true;
    return clicked;
}
