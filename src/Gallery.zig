const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Gallery = @This();

preset: usize = 0,
query: ui.TextBuffer = .{},
notifications: bool = true,
unread: bool = false,
volume: f32 = 0.65,
filter: usize = 0,
saved: bool = false,

pub fn view(self: *Gallery, c: *ui.Context) void {
    const system = design.presets[self.preset];
    const page = ui.div(c).column().wFull().grow().scrollY().itemsCenter().p(if (c.size.w < 600) 16 else 32);
    defer page.end();
    const body = ui.div(c).column().wFull().maxW(880).gap(22);
    defer body.end();
    {
        const top = ui.div(c).row().wFull().wrapRows(12).itemsCenter().justifyBetween();
        defer top.end();
        system.heading(c, "UI components");
        const choices = ui.div(c).row().gap(4);
        defer choices.end();
        for (design.presets, 0..) |preset, i| {
            if (ui.button(c, preset.name, .{ .variant = if (self.preset == i) .primary else .ghost, .focusable = true, .size = 13 }).clicked) self.preset = i;
        }
    }
    ui.divider(c);
    {
        const colors = ui.div(c).row().wFull().gap(8);
        defer colors.end();
        const t = c.theme;
        for ([_]ui.Color{ t.background, t.surface, t.border, t.muted, t.text, t.accent }, [_][]const u8{ "Base", "Surface", "Border", "Muted", "Text", "Action" }) |color, name| {
            const item = ui.div(c).column().grow().gap(7);
            defer item.end();
            ui.div(c).wFull().h(42).bg(color).border(t.border).rounded(system.radius).end();
            ui.text(c, name, .{ .size = 12, .color = t.muted });
        }
    }
    ui.divider(c);
    const columns = if (c.size.w >= 740) ui.div(c).row().wFull().gap(48) else ui.div(c).column().wFull().gap(24);
    defer columns.end();
    {
        const left = ui.div(c).column().grow().gap(system.gap);
        defer left.end();
        section(c, "Buttons");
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
            }
            if (design.link(c, "Clear search")) self.query.set("");
            _ = ui.button(c, "Disabled", .{ .disabled = true });
        }
        ui.divider(c);
        section(c, "Text input");
        _ = system.field(c, &self.query, "Search", "Find a room", false);

        ui.divider(c);
        section(c, "Typography");
        system.heading(c, "Room title");
        ui.text(c, "Message text", .{ .size = system.control });
        ui.text(c, "Edited yesterday", .{ .size = 13, .color = c.theme.muted });
    }
    {
        const right = ui.div(c).column().grow().gap(system.gap);
        defer right.end();
        section(c, "Selection");
        _ = ui.segmented(c, &.{ "All", "Direct", "Groups" }, &self.filter);
        _ = ui.toggle(c, "Notifications", &self.notifications);
        _ = ui.checkbox(c, "Unread only", &self.unread);
        ui.divider(c);
        section(c, "Slider and progress");
        _ = ui.slider(c, &self.volume, .{ .label = "Progress", .width = .fill });
        ui.progress(c, self.volume, .fill);
        ui.divider(c);
        section(c, "Room list");
        const find = @import("std").ascii.findIgnoreCase;
        const group = self.filter != 1 and find("Zatrix design", self.query.text()) != null;
        const direct = self.filter != 2 and !self.unread and find("Morgan", self.query.text()) != null;
        if (group) design.room(c, "Z", "Zatrix design", 3, 1);
        if (direct) design.room(c, "M", "Morgan", 0, 0);
        if (!group and !direct) ui.text(c, "No matching rooms", .{ .color = c.theme.muted });
    }
}

fn section(c: *ui.Context, name: []const u8) void {
    ui.text(c, name, .{ .size = 17, .weight = .semibold });
}
