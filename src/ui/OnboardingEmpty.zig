const ui = @import("nanoui").ui;
const design = @import("../design.zig");

/// Renders an empty filter state with a recovery action.
pub fn emptyFilter(c: *ui.Context, sys: design.System, heading: []const u8, detail: []const u8, action_label: []const u8) bool {
    const tk = sys.tokens;
    const box = ui.div(c).column().wFull().p(24).itemsCenter().gap(10).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    design.icon(c, .search, 22, tk.on_surface_variant);
    ui.text(c, heading, .{ .size = sys.scaleFont(14), .weight = .semibold, .color = sys.theme.text });
    ui.text(c, detail, .{ .size = sys.scaleFont(12), .color = tk.on_surface_variant, .wrap = true });
    return ui.button(c, action_label, .{ .variant = .ghost, .size = 12, .focusable = true }).clicked;
}

/// Renders the timeline header shown when a room has no cached messages. With `has_earlier`, the
/// server holds history that was not loaded, so this is not the beginning.
pub fn noMessages(c: *ui.Context, sys: design.System, room_title: []const u8, encrypted: bool, has_earlier: bool) void {
    const tk = sys.tokens;
    const box = ui.div(c).column().wFull().p(20).itemsCenter().gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    design.icon(c, if (encrypted) .lock else .forum, 22, if (encrypted) tk.success else tk.on_surface_variant);
    ui.text(c, if (has_earlier) room_title else c.print("Beginning of {s}", .{room_title}), .{ .size = sys.scaleFont(15), .weight = .semibold, .color = sys.theme.text });
    ui.text(
        c,
        if (encrypted)
            "This room is encrypted. Messages show once this device has their keys."
        else
            "No recent messages",
        .{ .size = sys.scaleFont(12), .color = tk.on_surface_variant, .wrap = true },
    );
}
