const ui = @import("nanoui").ui;
const design = @import("../design.zig");

/// Renders the Stitch "No matching rooms / messages" empty state with a recovery button.
pub fn emptyFilter(c: *ui.Context, sys: design.System, heading: []const u8, detail: []const u8, action_label: []const u8) bool {
    const tk = sys.tokens;
    const box = ui.div(c).column().wFull().p(24).itemsCenter().gap(10).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    design.icon(c, .search, 22, tk.on_surface_variant);
    ui.text(c, heading, .{ .size = sys.scaleFont(14), .weight = .semibold, .color = sys.theme.text });
    ui.text(c, detail, .{ .size = sys.scaleFont(12), .color = tk.on_surface_variant, .wrap = true });
    return ui.button(c, action_label, .{ .variant = .ghost, .size = 12, .focusable = true }).clicked;
}

/// Renders the Stitch "Beginning of #room" timeline empty header.
pub fn beginningOfRoom(c: *ui.Context, sys: design.System, room_title: []const u8, encrypted: bool) void {
    const tk = sys.tokens;
    const box = ui.div(c).column().wFull().p(20).itemsCenter().gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    design.icon(c, if (encrypted) .lock else .forum, 22, if (encrypted) tk.success else tk.on_surface_variant);
    ui.text(c, c.print("Beginning of {s}", .{room_title}), .{ .size = sys.scaleFont(15), .weight = .semibold, .color = sys.theme.text });
    ui.text(
        c,
        if (encrypted)
            "This room is encrypted. History will appear here once E2EE key sharing is available."
        else
            "No recent messages",
        .{ .size = sys.scaleFont(12), .color = tk.on_surface_variant, .wrap = true },
    );
}

pub const WelcomeAction = enum { none, open_spaces, open_settings, return_to_room };

/// Renders the Stitch Home / Welcome overview screen when selected from the Spaces rail.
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

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 16 else 28).gap(20);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(780).gap(20);
    defer inner.end();

    // Welcome Header
    {
        const hdr = if (compact) ui.div(c).column().wFull().gap(10) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
        const title_col = ui.div(c).column().gap(4);
        ui.text(c, "Welcome to Zatrix", .{ .size = sys.scaleFont(22), .weight = .bold });
        ui.text(c, c.print("Signed in as {s}", .{user_id}), .{ .size = sys.scaleFont(13), .color = tk.on_surface_variant });
        title_col.end();
        if (active_room_title) |title| {
            if (ui.button(c, c.print("Return to {s}", .{title}), .{ .variant = .primary, .size = 13, .focusable = true }).clicked) {
                action = .return_to_room;
            }
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    // Status metric cards
    {
        const grid = if (compact) ui.div(c).column().wFull().gap(10) else ui.div(c).row().wFull().gap(12);
        metricCard(c, sys, "Unread mentions", c.print("{d}", .{unread_mentions}), "Across joined rooms", if (unread_mentions > 0) tk.mention else sys.theme.text);
        metricCard(c, sys, "Conversations", c.print("{d}", .{room_count}), "Available locally", sys.theme.text);
        metricCard(c, sys, "Connection", if (online) "Online" else "Offline", if (online) "Workspace up to date" else "Showing cached rooms", if (online) tk.success else tk.warning);
        grid.end();
    }

    // Quick actions
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Workspace setup", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const row1 = ui.div(c).row().wFull().itemsCenter().gap(10);
        design.icon(c, .palette, 16, tk.info);
        const c1 = ui.div(c).column().grow().gap(2);
        ui.text(c, "Appearance & theme presets", .{ .size = 13, .weight = .medium });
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
        ui.text(c, "Spaces directory", .{ .size = 13, .weight = .medium });
        ui.text(c, "Browse rooms and sub-spaces in your workspace.", .{ .size = 12, .color = tk.on_surface_variant });
        c2.end();
        if (ui.button(c, "Browse spaces", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .open_spaces;
        }
        row2.end();
    }

    // Keyboard shortcuts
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
