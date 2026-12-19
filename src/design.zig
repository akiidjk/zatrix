const ui = @import("nanoui").ui;
const Color = ui.Color;

pub const System = struct {
    name: []const u8,
    theme: ui.Theme,
    gap: f32 = 16,
    radius: f32 = 8,
    title: f32 = 30,
    control: f32 = 15,

    pub fn apply(self: System, c: *ui.Context) void {
        c.theme = self.theme;
        c.theme_chosen = self.theme;
    }

    pub fn heading(self: System, c: *ui.Context, title: []const u8) void {
        ui.text(c, title, .{ .size = self.title, .weight = .bold });
    }

    pub fn primary(self: System, c: *ui.Context, label: []const u8) bool {
        return ui.button(c, label, .{ .variant = .primary, .width = .fill, .size = self.control, .focusable = true }).clicked;
    }

    pub fn field(self: System, c: *ui.Context, buf: *ui.TextBuffer, label: []const u8, hint: []const u8, secret: bool) bool {
        const group = ui.div(c).column().wFull().gap(7);
        defer group.end();
        ui.text(c, label, .{ .size = 13, .weight = .medium });
        const result = ui.textField(c, buf, .{ .size = self.control, .placeholder = hint, .password = secret, .width = .fill });
        // NanoUI 0.15 records undo snapshots even for masked fields.
        if (secret) {
            if (c.edits.getPtr(buf.last_id)) |edit| {
                for (&edit.undo.snaps) |*snap| @import("std").crypto.secureZero(u8, snap.bytes);
                edit.undo.deinit(c.gpa);
            }
        }
        return result.submitted;
    }
};

fn palette(dark: bool, accent: Color, ink: Color) ui.Theme {
    const text: Color = if (dark) .hex(0xf6f6f6) else .hex(0x161616);
    return .{
        .dark = dark,
        .background = if (dark) .hex(0x101010) else .hex(0xf7f7f5),
        .surface = if (dark) .hex(0x1b1b1b) else .white,
        .surface_hover = if (dark) .hex(0x303030) else .hex(0xededeb),
        .border = if (dark) .hex(0x393939) else .hex(0xcececb),
        .muted = if (dark) .hex(0xababab) else .hex(0x60605e),
        .text = text,
        .accent = accent,
        .accent_hover = accent.mix(ink, 0.16),
        .accent_text = ink,
        .track = if (dark) .hex(0x353535) else .hex(0xdcdcd9),
        .knob = .white,
        .danger = text,
        .danger_text = if (dark) .black else .white,
        .success = if (dark) .hex(0x777777) else .hex(0x444444),
        .warning = text,
        .info = text,
        .shadow = .transparent,
    };
}

pub const presets = [_]System{
    .{ .name = "Mono", .theme = palette(true, .white, .black) },
    .{ .name = "Paper", .theme = palette(false, .black, .white), .gap = 18, .radius = 3, .title = 32 },
    .{ .name = "Cobalt", .theme = blk: {
        var t = palette(true, .hex(0x4768ef), .white);
        t.background = .hex(0x0d111c);
        t.surface = .hex(0x191f30);
        t.border = .hex(0x343e58);
        t.success = t.accent;
        break :blk t;
    }, .radius = 12, .gap = 14 },
};

pub fn link(c: *ui.Context, label: []const u8) bool {
    return ui.button(c, label, .{ .variant = .ghost, .size = 13, .focusable = true }).clicked;
}

pub fn brand(c: *ui.Context) void {
    const row = ui.div(c).row().itemsCenter().gap(9);
    defer row.end();
    const cv = ui.canvas(c, .{ .width = .{ .px = 24 }, .height = .{ .px = 22 } });
    for (0..3) |i| {
        const x: f32 = @floatFromInt(i * 7);
        cv.line(.{ .x = x + 2, .y = 18 }, .{ .x = x + 8, .y = 4 }, .{ .width = 4, .color = c.theme.text });
    }
    ui.text(c, "Zatrix", .{ .weight = .bold, .size = 20 });
}

// Offset contours give the mark depth without a bitmap or platform font.
pub fn artwork(c: *ui.Context) void {
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const scale = @min(cv.size.w / 360, cv.size.h / 360);
    const x = cv.size.w / 2 - 136 * scale;
    const y = cv.size.h / 2 - 142 * scale;
    for (0..32) |i| {
        const t = @as(f32, @floatFromInt(i)) / 31;
        const ox = x + 58 * (1 - t) * scale;
        const oy = y + 78 * t * scale;
        const color = c.theme.background.mix(c.theme.accent, 0.18 + 0.82 * t);
        const points = [_][2]f32{ .{ 0, 0 }, .{ 214, 0 }, .{ 214, 39 }, .{ 78, 164 }, .{ 214, 164 }, .{ 214, 206 }, .{ 0, 206 }, .{ 0, 167 }, .{ 136, 42 }, .{ 0, 42 }, .{ 0, 0 } };
        for (points[0..10], points[1..]) |a, b| {
            cv.line(.{ .x = ox + scale * a[0], .y = oy + scale * a[1] }, .{ .x = ox + scale * b[0], .y = oy + scale * b[1] }, .{ .width = if (i == 31) 1.8 else 0.85, .color = color });
        }
    }
}

fn pill(c: *ui.Context, label: []const u8, bg: Color, fg: Color, border_color: ?Color) void {
    var box = ui.div(c).px(8).py(2).rounded(10).bg(bg);
    if (border_color) |b| box = box.border(b);
    defer box.end();
    ui.text(c, label, .{ .size = 11, .weight = .semibold, .color = fg });
}

pub fn room(c: *ui.Context, initial: []const u8, title: []const u8, unread: usize, highlight: usize) void {
    const row = ui.div(c).row().wFull().itemsCenter().gap(12);
    defer row.end();
    {
        const avatar = ui.div(c).size(34, 34).roundedFull().bg(c.theme.surface_hover).center();
        defer avatar.end();
        ui.text(c, initial, .{ .weight = .bold });
    }
    ui.text(c, title, .{ .weight = if (unread > 0 or highlight > 0) .semibold else .regular, .truncate = .ellipsis });
    ui.spacer(c);
    // Use `@` text prefix alongside solid accent fill (`accent_text` on `accent` >= 4.5:1 in all
    // presets including Cobalt) so mentions never rely on color alone and remain legible on hover.
    if (highlight > 0) {
        const count = @max(unread, highlight);
        const label = if (count > 99) "@ 99+" else c.print("@ {d}", .{count});
        pill(c, label, c.theme.accent, c.theme.accent_text, null);
    } else if (unread > 0) {
        const label = if (unread > 99) "99+" else c.print("{d}", .{unread});
        pill(c, label, c.theme.background, c.theme.text, c.theme.border);
    }
}
