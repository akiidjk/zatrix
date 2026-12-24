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
            "Encrypted room. History appears here once keys are available."
        else
            "No recent messages",
        .{ .size = sys.scaleFont(12), .color = tk.on_surface_variant, .wrap = true },
    );
}

pub const WelcomeAction = enum { none, open_spaces, open_settings, return_to_room };

/// Renders the Home overview screen selected from the Spaces rail.
pub fn welcome(
    c: *ui.Context,
    sys: design.System,
    user_id: []const u8,
    unread_mentions: u64,
    room_count: usize,
    online: bool,
    active_room_title: ?[]const u8,
) WelcomeAction {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: WelcomeAction = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (compact and design.iconButton(c, "home-back", .chevron_left, false, sys, "Back")) {
            action = .return_to_room;
        }
        design.icon(c, .home, 16, tk.on_surface_variant);
        ui.text(c, "Home", .{ .size = sys.scaleFont(14), .weight = .semibold });
        ui.spacer(c);
        if (!compact) {
            if (active_room_title) |title| {
                if (ui.button(c, c.print("Return to {s}", .{title}), .{ .variant = .primary, .size = 12, .focusable = true }).clicked) {
                    action = .return_to_room;
                }
            }
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 16 else 24).gap(20);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(780).gap(20);
    defer inner.end();

    {
        const title_col = ui.div(c).column().wFull().gap(4);
        ui.text(c, "Welcome to Zatrix", .{ .size = sys.scaleFont(22), .weight = .bold });
        ui.text(c, c.print("Signed in as {s}", .{user_id}), .{ .size = sys.scaleFont(13), .color = tk.on_surface_variant });
        title_col.end();
    }

    {
        const grid = if (compact) ui.div(c).column().wFull().gap(10) else ui.div(c).row().wFull().gap(12);
        metricCard(c, sys, "Unread mentions", c.print("{d}", .{unread_mentions}), "Across joined rooms", if (unread_mentions > 0) tk.mention else sys.theme.text);
        metricCard(c, sys, "Conversations", c.print("{d}", .{room_count}), "Available locally", sys.theme.text);
        metricCard(c, sys, "Connection", if (online) "Online" else "Offline", if (online) "Synced with homeserver" else "Showing cached rooms", if (online) tk.success else tk.warning);
        grid.end();
    }

    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Workspace setup", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const row0 = ui.div(c).row().wFull().itemsCenter().gap(10);
        design.icon(c, .check_circle, 16, if (online) tk.success else tk.warning);
        const c0 = ui.div(c).column().grow().gap(2);
        ui.text(c, if (online) "Account connected" else "Offline cache active", .{ .size = 13, .weight = .medium });
        ui.text(c, if (online) "Rooms and Spaces follow your homeserver" else "Showing what is stored on this device", .{ .size = 12, .color = tk.on_surface_variant });
        c0.end();
        design.statusChip(c, sys, if (online) "READY" else "OFFLINE", if (online) .success else .warning);
        row0.end();
        design.hLine(c, tk.outline_variant);
        const row1 = ui.div(c).row().wFull().itemsCenter().gap(10);
        design.icon(c, .palette, 16, tk.info);
        const c1 = ui.div(c).column().grow().gap(2);
        ui.text(c, "Appearance & themes", .{ .size = 13, .weight = .medium });
        ui.text(c, "Switch between Mono, Paper, and Cobalt or adjust density.", .{ .size = 12, .color = tk.on_surface_variant });
        c1.end();
        if (ui.button(c, "Customize", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .open_settings;
        }
        row1.end();
        design.hLine(c, tk.outline_variant);
        const row2 = ui.div(c).row().wFull().itemsCenter().gap(10);
        design.icon(c, .spaces, 16, tk.success);
        const c2 = ui.div(c).column().grow().gap(2);
        ui.text(c, "Rooms & directory", .{ .size = 13, .weight = .medium });
        ui.text(c, "Join a room, create a new one, or browse your space.", .{ .size = 12, .color = tk.on_surface_variant });
        c2.end();
        if (ui.button(c, "Browse spaces", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .open_spaces;
        }
        row2.end();
    }

    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Keyboard-first navigation", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const rows = [_][2][]const u8{
            .{ "Quick switcher", "Ctrl+K" },
            .{ "Command palette", "Ctrl+Shift+P" },
            .{ "Filter rooms", "Ctrl+F" },
            .{ "Preferences & themes", "Ctrl+," },
        };
        for (rows, 0..) |pair, i| {
            if (i > 0) design.hLine(c, tk.outline_variant);
            const r = ui.div(c).row().wFull().itemsCenter().justifyBetween().py(3);
            ui.text(c, pair[0], .{ .size = 12, .color = tk.on_surface_variant });
            design.kbdTag(c, sys, pair[1]);
            r.end();
        }
    }

    return action;
}

fn metricCard(c: *ui.Context, sys: design.System, label: []const u8, value: []const u8, sub: []const u8, val_color: ui.Color) void {
    const tk = sys.tokens;
    const card = ui.div(c).column().grow().p(14).gap(4).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer card.end();
    ui.text(c, label, .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
    ui.text(c, value, .{ .size = sys.scaleFont(20), .weight = .bold, .color = val_color });
    ui.text(c, sub, .{ .size = 11, .color = tk.on_surface_variant });
}
