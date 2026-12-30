const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Gallery = @This();

preset: usize = 0,
query: ui.TextBuffer = .{},
notifications: bool = true,
unread: bool = false,
volume: f32 = 0.65,
filter: usize = 0,
tab_idx: usize = 0,
saved: bool = false,

pub fn view(self: *Gallery, c: *ui.Context, system: design.System, custom: *design.ThemeCustomization) void {
    const tk = system.tokens;
    const page = ui.div(c).column().wFull().grow().scrollY().itemsCenter().p(if (c.size.w < 600) 16 else 28);
    defer page.end();
    const body = ui.div(c).column().wFull().maxW(920).gap(20);
    defer body.end();

    // Header + preset switcher
    {
        const top = ui.div(c).row().wFull().wrapRows(12).itemsCenter().justifyBetween();
        defer top.end();
        const heading_col = ui.div(c).column().gap(4);
        system.heading(c, "UI components");
        ui.text(c, "Mono, Paper, and Cobalt themes.", .{ .size = system.size(.body), .color = tk.on_surface_variant });
        heading_col.end();
        const choices = ui.div(c).row().gap(4);
        defer choices.end();
        for (design.presets, 0..) |preset, i| {
            if (ui.button(c, preset.name, .{ .variant = if (self.preset == i and custom.palette == null) .primary else .ghost, .focusable = true, .size = system.size(.body) }).clicked) {
                self.preset = i;
                custom.palette = null;
            }
        }
    }
    design.hLine(c, tk.outline_variant);

    // Tonal surface hierarchy ramp
    {
        const ramp = ui.div(c).column().wFull().gap(8);
        section(c, system, "Tonal surfaces");
        const colors = ui.div(c).row().wFull().gap(8).wrapRows(8);
        for ([_]ui.Color{
            tk.surface_lowest,
            tk.surface_low,
            tk.surface,
            tk.surface_high,
            tk.surface_highest,
            tk.outline_variant,
            system.theme.text,
            system.theme.accent,
        }, [_][]const u8{
            "Lowest",
            "Low",
            "Surface",
            "High",
            "Highest",
            "Border",
            "Text",
            "Primary",
        }) |color, name| {
            const item = ui.div(c).column().grow().gap(5);
            ui.div(c).wFull().h(36).bg(color).border(tk.outline_variant).borderW(1).rounded(system.radius).end();
            ui.text(c, name, .{ .size = system.size(.caption), .color = tk.on_surface_variant });
            item.end();
        }
        colors.end();
        ramp.end();
    }

    // Semantic status tokens & badges
    {
        const row = ui.div(c).row().wFull().gap(8).wrapRows(6).itemsCenter();
        ui.text(c, "Status:", .{ .size = system.size(.label), .weight = .medium, .color = tk.on_surface_variant });
        design.statusChip(c, system, "Verified", .success);
        design.statusChip(c, system, "Syncing", .info);
        design.statusChip(c, system, "Queued", .warning);
        design.statusChip(c, system, "Offline", .danger);
        design.badge(c, system, "12", system.theme.accent, system.theme.accent_text, null);
        design.badge(c, system, "@ 3", tk.mention, tk.on_mention, null);
        design.kbdTag(c, system, system.keys("K"));
        row.end();
    }
    design.hLine(c, tk.outline_variant);

    const columns = if (c.size.w >= 740) ui.div(c).row().wFull().gap(36) else ui.div(c).column().wFull().gap(20);
    defer columns.end();
    {
        const left = ui.div(c).column().grow().gap(system.gap);
        defer left.end();
        section(c, system, "Buttons");
        if (system.primary(c, if (self.saved) "Saved" else "Save changes")) self.saved = !self.saved;
        {
            const buttons = ui.div(c).row().gap(8).wrapRows(6);
            defer buttons.end();
            if (ui.button(c, "Reset", .{ .focusable = true }).clicked) {
                self.saved = false;
                self.query.set("");
                self.notifications = true;
                self.unread = false;
                self.volume = 0.65;
                self.filter = 0;
                self.tab_idx = 0;
            }
            if (design.link(c, system, "Clear search")) self.query.set("");
            _ = ui.button(c, "Disabled", .{ .disabled = true });
            _ = ui.button(c, "Leave room", .{ .variant = .danger, .size = system.size(.body) });
        }
        design.hLine(c, tk.outline_variant);
        section(c, system, "Text input");
        _ = system.field(c, &self.query, "Search", "Find a room", false);

        design.hLine(c, tk.outline_variant);
        section(c, system, "Typography");
        system.heading(c, "Room title");
        ui.text(c, "Message text", .{ .size = system.control });
        ui.text(c, "@elena:zatrix.dev · 14:22 UTC", .{ .size = system.size(.label), .color = tk.on_surface_variant });
    }
    {
        const right = ui.div(c).column().grow().gap(system.gap);
        defer right.end();
        section(c, system, "Selection & tabs");
        _ = design.segmented(c, system, &.{ "All", "Direct", "Groups" }, &self.filter);
        {
            const pills = ui.div(c).row().wFull().gap(6).wrapRows(4);
            if (design.tabButton(c, "g-tab-0", "Members", self.tab_idx == 0, system)) self.tab_idx = 0;
            if (design.tabButton(c, "g-tab-1", "Media", self.tab_idx == 1, system)) self.tab_idx = 1;
            if (design.tabButton(c, "g-tab-2", "Files", self.tab_idx == 2, system)) self.tab_idx = 2;
            pills.end();
        }
        _ = design.toggle(c, system, "Notifications", &self.notifications);
        _ = design.checkbox(c, system, "Unread only", &self.unread);
        design.hLine(c, tk.outline_variant);
        section(c, system, "Slider and progress");
        _ = ui.slider(c, &self.volume, .{ .label = "Progress", .width = .fill });
        ui.progress(c, self.volume, .fill);
        design.hLine(c, tk.outline_variant);
        section(c, system, "Room list");
        const find = std.ascii.findIgnoreCase;
        const group = self.filter != 1 and find("Zatrix design", self.query.text()) != null;
        const direct = self.filter != 2 and !self.unread and find("Morgan", self.query.text()) != null;
        if (group) design.roomRow(c, system, .{ .initial = "Z", .avatars = null, .url = null, .title = "Zatrix design", .subtitle = "12 members", .unread = 3, .highlight = 1, .selected = true });
        if (direct) design.roomRow(c, system, .{ .initial = "M", .avatars = null, .url = null, .title = "Morgan", .subtitle = "Direct message" });
        if (!group and !direct) ui.text(c, "No matching rooms", .{ .color = tk.on_surface_variant });
    }
}

fn section(c: *ui.Context, system: design.System, name: []const u8) void {
    ui.text(c, name, .{ .size = system.size(.title), .weight = .semibold });
}
