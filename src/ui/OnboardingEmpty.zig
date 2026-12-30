const ui = @import("nanoui").ui;
const design = @import("../design.zig");

/// Renders an empty filter state with a recovery action.
pub fn emptyFilter(c: *ui.Context, sys: design.System, heading: []const u8, detail: []const u8, action_label: []const u8) bool {
    const tk = sys.tokens;
    const box = ui.div(c).column().wFull().p(24).itemsCenter().gap(10).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    design.icon(c, .search, 22, tk.on_surface_variant);
    ui.text(c, heading, .{ .size = sys.size(.message), .weight = .semibold, .color = sys.theme.text });
    ui.text(c, detail, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
    return ui.button(c, action_label, .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked;
}

/// Renders the timeline header shown when a room has no cached messages. With `has_earlier`, the
/// server holds history that was not loaded, so this is not the beginning.
pub fn noMessages(c: *ui.Context, sys: design.System, room_title: []const u8, encrypted: bool, has_earlier: bool) void {
    const tk = sys.tokens;
    const box = ui.div(c).column().wFull().p(20).itemsCenter().gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    design.lockOr(c, sys, encrypted, .forum, 22);
    ui.text(c, if (has_earlier) room_title else sys.fmt(c, "Beginning of {s}", .{room_title}), .{ .size = sys.size(.title), .weight = .semibold, .color = sys.theme.text });
    ui.text(
        c,
        if (encrypted)
            sys.t("This room is encrypted. Messages show once this device has their keys.")
        else
            sys.t("No recent messages"),
        .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .text_align = .center },
    );
}
