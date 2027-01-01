const std = @import("std");
const i18n = @import("i18n.zig");
const Clock = @import("Clock.zig");
const Inbox = @import("Inbox.zig");
const Mentions = @import("ui/Mentions.zig");
pub const Palette = @import("Palette.zig");
const Avatars = @import("ui/Avatars.zig");
const MathCache = @import("ui/MathCache.zig");
const shortcuts = @import("shortcuts.zig");
const Presence = @import("ui/Presence.zig");
const RtcRoomBadge = @import("ui/RtcRoomBadge.zig");
const Spellcheck = @import("ui/Spellcheck.zig");
const DeepLink = @import("client/DeepLink.zig");
const ui = @import("nanoui").ui;
const Color = ui.Color;

const months = [_][]const u8{
    i18n.mark("January"),   i18n.mark("February"), i18n.mark("March"),    i18n.mark("April"),
    i18n.mark("May"),       i18n.mark("June"),     i18n.mark("July"),     i18n.mark("August"),
    i18n.mark("September"), i18n.mark("October"),  i18n.mark("November"), i18n.mark("December"),
};

/// Multiples of 4 px.
pub const space = struct {
    pub const xs: f32 = 4;
    pub const sm: f32 = 8;
    pub const md: f32 = 12;
    pub const lg: f32 = 16;
    pub const xl: f32 = 24;
    pub const xxl: f32 = 32;
    pub const rail: f32 = 56;
    pub const sidebar_default: f32 = 280;
    pub const side_panel: f32 = 320;
    pub const thread_panel: f32 = 360;
    /// Beside a side panel, the conversation has at least this, or the panel lies over it.
    pub const conversation_min: f32 = 400;
    /// The conversation is not wider than this, so that a line of text stays easy to follow.
    pub const reading_max: f32 = 820;
    pub const compact_breakpoint: f32 = 780;
    /// What can be clicked is at least this high, but for links within a text.
    pub const target_min: f32 = 24;
};

pub const radii = struct {
    pub const none: f32 = 0;
    pub const sm: f32 = 4;
    pub const default: f32 = 6;
    pub const md: f32 = 8;
    pub const lg: f32 = 10;
};

pub const Density = enum {
    compact,
    default,
    spacious,

    pub fn index(self: Density) usize {
        return switch (self) {
            .compact => 0,
            .default => 1,
            .spacious => 2,
        };
    }

    pub fn fromIndex(idx: usize) Density {
        return switch (idx) {
            0 => .compact,
            2 => .spacious,
            else => .default,
        };
    }

    pub fn label(self: Density) []const u8 {
        return switch (self) {
            .compact => i18n.mark("Compact"),
            .default => i18n.mark("Default"),
            .spacious => i18n.mark("Spacious"),
        };
    }

    pub fn messageGap(self: Density) f32 {
        return switch (self) {
            .compact => 10,
            .default => 16,
            .spacious => 22,
        };
    }

    pub fn groupGap(self: Density) f32 {
        return switch (self) {
            .compact => 2,
            .default => 4,
            .spacious => 8,
        };
    }

    pub fn rowPadY(self: Density) f32 {
        return switch (self) {
            .compact => 6,
            .default => 8,
            .spacious => 11,
        };
    }
};

pub const RadiusMode = enum {
    sharp,
    default,
    soft,

    pub fn index(self: RadiusMode) usize {
        return switch (self) {
            .sharp => 0,
            .default => 1,
            .soft => 2,
        };
    }

    pub fn fromIndex(idx: usize) RadiusMode {
        return switch (idx) {
            0 => .sharp,
            2 => .soft,
            else => .default,
        };
    }

    pub fn value(self: RadiusMode) f32 {
        return switch (self) {
            .sharp => 2,
            .default => radii.default,
            .soft => radii.lg,
        };
    }
};

pub const AccentSwatch = struct {
    name: []const u8,
    color: ?Color,
    ink: Color,
};

pub const accent_swatches = [_]AccentSwatch{
    .{ .name = i18n.mark("Preset"), .color = null, .ink = .white },
    .{ .name = i18n.mark("Cobalt"), .color = .hex(0x2f6fed), .ink = .white },
    .{ .name = i18n.mark("Emerald"), .color = .hex(0x2e9e6b), .ink = .hex(0x0b100e) },
    .{ .name = i18n.mark("Amber"), .color = .hex(0xd9822b), .ink = .hex(0x1a1207) },
    .{ .name = i18n.mark("Rose"), .color = .hex(0xe05252), .ink = .hex(0x1b1b1b) },
    .{ .name = i18n.mark("Slate"), .color = .hex(0x70737c), .ink = .white },
};

/// A panel that floats over the window at `anchor`: under it, or over it where that has no room.
pub const Popover = struct {
    backdrop: ui.Div,
    panel: ui.Div,
    /// A click outside, which goes to nothing else.
    beside: bool,

    pub fn end(self: Popover) void {
        self.panel.end();
        self.backdrop.end();
    }
};

pub fn popover(c: *ui.Context, sys: System, key: []const u8, anchor: ui.Rect, w: f32, h: f32) Popover {
    const margin = 8;
    // From the left edge of the anchor, or else to its right edge.
    const x = if (anchor.x + w + margin <= c.size.w) anchor.x else anchor.x + anchor.w - w;
    const below = anchor.y + anchor.h + 4;
    const y = if (below + h + margin <= c.size.h) below else if (anchor.y - 4 - h >= margin) anchor.y - 4 - h else c.size.h - h - margin;
    ui.key(c, key);
    const backdrop = ui.div(c).fixed().sizeFull().layer(10).occlude();
    const it = c.interact(backdrop.index, .{});
    const panel = ui.div(c).fixed().offset(@max(margin, @min(x, c.size.w - w - margin)), @max(margin, y)).w(w).maxH(@max(80, c.size.h - 2 * margin)).layer(10)
        .column().rounded(sys.radius_md).bg(sys.tokens.surface_low).border(sys.tokens.outline_variant).borderW(1).shadowLg().scrollY().occlude();
    return .{ .backdrop = backdrop, .panel = panel, .beside = it.clicked or it.secondary_clicked };
}

pub const ListKey = enum { up, down, choose };

/// Takes an arrow key, or what chooses an entry, from the field that is drawn next. Keys come by
/// themselves or as text operations.
pub fn takeListKey(c: *ui.Context, choosing: bool) ?ListKey {
    if (c.input.shift or c.input.alt or c.input.ctrl or c.input.cmd) return null;
    const key: ListKey = found: {
        if (c.input.key) |key| switch (key) {
            .up => break :found .up,
            .down => break :found .down,
            .enter, .tab => break :found .choose,
            else => {},
        };
        for (c.input.ops) |op| if (op == .command) switch (op.command) {
            .move_up => break :found .up,
            .move_down => break :found .down,
            .insert_newline, .insert_tab => break :found .choose,
            else => {},
        };
        return null;
    };
    if (key == .choose and !choosing) return null;
    c.input.key = null;
    c.input.ops = &.{};
    c.input.chars = "";
    c.changed = true;
    return key;
}

pub const MenuEntry = struct {
    label: []const u8,
    /// Before the label.
    icon: ?Icon = null,
    /// Something that is on or off, with a switch at the end that shows it.
    on: ?bool = null,
    /// Leads to another page of the menu.
    leads_on: bool = false,
    /// Starts a new group.
    apart: bool = false,
    danger: bool = false,
    /// A letter in a circle before the label.
    monogram: ?[]const u8 = null,
    /// How much is new there.
    badge: ?[]const u8 = null,
    /// One of the entries is where the user is now.
    is_current: bool = false,
};

/// Draws a menu at `anchor`, which the arrow keys go through. `note` is a line of text over the entries.
pub fn menu(c: *ui.Context, sys: System, key: []const u8, anchor: ui.Rect, title: []const u8, note: ?[]const u8, entries: []const MenuEntry) struct { chosen: ?usize, beside: bool } {
    const tk = sys.tokens;
    const entry_h = 32;
    var h: f32 = 12 + 26 + @as(f32, if (note != null) 36 else 0);
    for (entries, 0..) |entry, index| h += entry_h + @as(f32, if (entry.apart and index > 0) 9 else 0);
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    var w: f32 = 264;
    // With its icon and what is around both.
    for (entries) |entry| {
        var needed = @ceil(ui.measureText(c, entry.label, .{ .size = sys.size(.body), .weight = .medium }, null).w) + 66;
        if (entry.on != null) needed += 42;
        if (entry.leads_on) needed += 24;
        if (entry.monogram != null) needed += 32;
        if (entry.badge) |text| needed += @ceil(ui.measureText(c, text, .{ .size = sys.size(.caption), .weight = .semibold }, null).w) + 22;
        w = @max(w, needed);
    }
    const pop = popover(c, sys, key, anchor, @min(w, c.size.w - 16), h);
    defer pop.end();
    _ = pop.panel.p(6);
    {
        const head = ui.div(c).wFull().h(26).px(8).column().justifyCenter();
        ui.text(c, title, .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        head.end();
    }
    if (note) |text| {
        const box = ui.div(c).wFull().h(36).px(8);
        ui.text(c, text, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .max_lines = 2 });
        box.end();
    }
    const ids = c.alloc().alloc(u64, entries.len) catch return .{ .chosen = null, .beside = pop.beside };
    var chosen: ?usize = null;
    for (entries, ids, 0..) |entry, *id, index| {
        if (entry.apart and index > 0) {
            const line = ui.div(c).wFull().h(9).px(4).column().justifyCenter();
            hLine(c, tk.outline_variant);
            line.end();
        }
        const color = if (entry.danger) tk.@"error" else sys.theme.text;
        ui.key(c, c.print("entry:{d}:{s}", .{ index, entry.label }));
        const row = ui.div(c).row().wFull().h(entry_h).px(8).gap(10).itemsCenter().rounded(sys.radius_sm).bg(tk.surface_low).hover(if (entry.danger) tk.error_container else tk.surface_highest).control();
        defer row.end();
        ui.access.describe(c, row.index, .{
            .role = if (entry.on != null) .switch_toggle else .button,
            .label = if (entry.badge) |text| c.print("{s}, {s}", .{ entry.label, text }) else entry.label,
            .selected = entry.on orelse entry.is_current,
        });
        if (entry.icon) |kind| icon(c, kind, 16, if (entry.danger) color else tk.on_surface_variant);
        if (entry.monogram) |letter| {
            const mark = ui.div(c).size(22, 22).roundedFull().bg(tk.surface_highest).border(tk.outline_variant).borderW(1).center();
            ui.text(c, letter, .{ .size = sys.size(.caption), .weight = .semibold, .color = color });
            mark.end();
        }
        const words = ui.div(c).row().grow().minW(0);
        ui.text(c, entry.label, .{ .size = sys.size(.body), .weight = .medium, .color = color, .truncate = .ellipsis });
        words.end();
        if (entry.badge) |text| badge(c, sys, text, sys.theme.accent, sys.theme.accent_text, null);
        if (entry.on) |on| switchMark(c, sys, on);
        if (entry.leads_on) icon(c, .chevron_right, 16, tk.on_surface_variant);
        const it = c.interact(row.index, .{ .focusable = true });
        id.* = it.id;
        if (it.clicked) chosen = index;
    }
    if (ids.len > 0) if (takeListKey(c, false)) |arrow| {
        const n = ids.len;
        const at = std.mem.findScalar(u64, ids, c.focus);
        c.focus = ids[if (at) |i| (i + if (arrow == .up) n - 1 else 1) % n else if (arrow == .up) n - 1 else 0];
    };
    return .{ .chosen = chosen, .beside = pop.beside };
}

/// The switch of something that is on or off, in a control that says so itself.
fn switchMark(c: *ui.Context, sys: System, on: bool) void {
    const track = ui.div(c).row().size(32, 18).roundedFull().px(2).itemsCenter().bg(if (on) sys.theme.accent else sys.tokens.surface_highest).border(if (on) sys.theme.accent else sys.tokens.outline).borderW(1);
    if (on) ui.spacer(c);
    ui.div(c).size(12, 12).roundedFull().bg(if (on) sys.theme.accent_text else sys.tokens.on_surface_variant).end();
    track.end();
}

/// The text area for messages, for a box that frames it. Its result says whether to send.
pub fn composer(c: *ui.Context, sys: System, text: *ui.TextBuffer, placeholder: []const u8, size: f32) ui.TextFieldResult {
    // One line is a small target, so the space around it takes clicks too.
    const box = ui.div(c).column().wFull().px(4).py(7);
    defer box.end();
    if (box.clicked()) text.focus();
    if (c.hot == box.id()) {
        c.cursor_hand = false;
        c.cursor_text = true;
    }
    // Offered first on every system. As a key, macOS gives the field another command or none.
    const enter = ui.Shortcut.enter;
    const sends = c.focus_is_text and c.focus == text.last_id and
        (c.shortcut(.{ .key = enter, .cmd = true }) or c.shortcut(.{ .key = enter, .ctrl = true }));
    const has_spelling = if (sys.spelling) |spelling| spelling.attach(c, text) else false;
    defer if (has_spelling) Spellcheck.detach(c);
    var result = ui.textArea(c, text, .{
        .placeholder = placeholder,
        .size = size,
        .spelling = has_spelling,
        .submit_on_return = sys.chat.enter_sends or c.input.ctrl or c.input.cmd,
    });
    result.submitted = result.submitted or sends;
    return result;
}

/// Semantic and surface tokens beyond NanoUI's base `ui.Theme`.
pub const Tokens = struct {
    surface_lowest: Color,
    surface_low: Color,
    surface: Color,
    surface_high: Color,
    surface_highest: Color,
    outline: Color,
    outline_variant: Color,
    primary_container: Color,
    on_primary_container: Color,
    primary_tint: Color,
    on_primary_tint: Color,
    secondary: Color,
    on_surface_variant: Color,
    success: Color,
    on_success: Color,
    success_container: Color,
    on_success_container: Color,
    warning: Color,
    on_warning: Color,
    warning_container: Color,
    on_warning_container: Color,
    @"error": Color,
    /// What `on_error` is drawn on. `error` itself is for text, which needs a lighter red in the dark.
    error_fill: Color,
    on_error: Color,
    error_container: Color,
    on_error_container: Color,
    info: Color,
    on_info: Color,
    mention: Color,
    on_mention: Color,
    /// The lock of what is encrypted. Yellow, while `warning` is orange.
    lock: Color,
};

pub const Tone = enum { neutral, info, success, warning, danger };

/// How conversations look and behave.
pub const Chat = struct {
    clock: Clock = .{},
    /// Otherwise Ctrl+Enter does, and Enter starts a new line.
    enter_sends: bool = true,
    /// Bold, lists, code and more. Otherwise a text shows as it was typed.
    markdown: bool = true,
    /// Messages of the same author within a few minutes share one header.
    grouped: bool = true,
    avatars: bool = true,
    /// The buttons over the message under the pointer.
    hover_actions: bool = true,
    /// Loads a picture once it is in view.
    auto_pictures: bool = true,
    picture_size: enum { small, medium, large } = .medium,

    pub fn pictureBox(self: Chat) ui.Size {
        return switch (self.picture_size) {
            .small => .{ .w = 240, .h = 180 },
            .medium => .{ .w = 400, .h = 300 },
            .large => .{ .w = 640, .h = 480 },
        };
    }
};

pub const ThemeCustomization = struct {
    accent_swatch: usize = 0,
    density: Density = .default,
    radius_mode: RadiusMode = .default,
    font_scale: f32 = 1.0,
    high_contrast: bool = false,
    reduced_motion: bool = false,
    rtl: bool = false,
    /// Mono or Paper, whichever goes with the system. Ends once the user chooses another theme.
    follow_system_theme: bool = false,
    chat: Chat = .{},
    /// Instead of those of the preset.
    palette: ?Palette = null,

    pub fn isCustom(self: ThemeCustomization) bool {
        return self.palette != null or self.accent_swatch != 0 or
            self.density != .default or
            self.radius_mode != .default or
            @abs(self.font_scale - 1.0) > 0.01 or
            self.high_contrast or
            self.reduced_motion or
            self.rtl;
    }

    /// What the page of the appearance sets. The rest has pages of its own.
    pub fn resetAppearance(self: *ThemeCustomization) void {
        self.* = .{ .high_contrast = self.high_contrast, .reduced_motion = self.reduced_motion, .rtl = self.rtl, .chat = self.chat };
    }
};

/// What a text is, which decides its size. Letters and signs that fill a box of a fixed size, like the
/// initial of an avatar or an emoji to choose, have a size of their own.
pub const TextRole = enum {
    /// Times, counts and hints beside something else.
    caption,
    /// Names of fields and explanations.
    label,
    /// Controls, lists and names.
    body,
    /// What people write.
    message,
    /// Over a page, a dialog or a part of one.
    title,
    /// The one big line of a page.
    heading,
};

/// A setting that is looked for while its page is drawn, by its English title.
pub const Target = struct {
    title: []const u8,
    /// Stands in for it if the page does not show it now.
    under: ?[]const u8 = null,
    node: ?u32 = null,
    beside: ?u32 = null,
};

pub const System = struct {
    name: []const u8,
    theme: ui.Theme,
    tokens: Tokens,
    gap: f32 = 16,
    radius: f32 = radii.default,
    /// Of what is small, or inside of something with `radius`.
    radius_sm: f32 = radii.sm,
    /// Of what lies over the page, like a dialog.
    radius_md: f32 = radii.md,
    title: f32 = 28,
    control: f32 = 13,
    font_scale: f32 = 1.0,
    density: Density = .default,
    high_contrast: bool = false,
    reduced_motion: bool = false,
    rtl: bool = false,
    follows_system_theme: bool = false,
    chat: Chat = .{},
    /// Takes a clicked link to a room or a person, which opens here. Without it, the browser does.
    matrix_links: ?*DeepLink.Pending = null,
    /// Whom the texts mention, for their names and colors.
    people: Mentions.People = .{},
    /// Loads custom emojis. Without it, their names show.
    pictures: ?*Avatars = null,
    /// Draws formulas. Without it, they are Unicode text.
    math: ?*MathCache = null,
    /// Marks wrong words in the composers. Without it, they have no marks.
    spelling: ?*Spellcheck = null,
    locale: i18n.Locale = .en,
    /// Milliseconds of UTC, to tell what is today. 0 where that is not known.
    now_ms: u64 = 0,
    /// Whose keys the hints name.
    os: shortcuts.Os = shortcuts.native,
    /// What the settings scroll to.
    target: ?*Target = null,

    /// This setting is looked for, so its page opens what holds it.
    pub fn wants(self: System, source: []const u8) bool {
        return if (self.target) |target| std.mem.eql(u8, target.title, source) else false;
    }

    /// What is drawn next is the setting with this title. True if it is the one that is asked for.
    pub fn anchor(self: System, c: *ui.Context, source: []const u8) bool {
        const target = self.target orelse return false;
        const node: u32 = @intCast(c.nodes.items.len);
        if (target.under) |under| if (std.mem.eql(u8, under, source)) {
            target.beside = node;
        };
        if (!self.wants(source)) return false;
        target.node = node;
        return true;
    }

    /// The text in the language of the user.
    pub fn t(self: System, comptime source: []const u8) []const u8 {
        return self.locale.t(source);
    }

    pub fn fmt(self: System, c: *ui.Context, comptime source: []const u8, args: anytype) []const u8 {
        return self.locale.fmt(c, source, args);
    }

    /// Of a text that `i18n.mark` kept.
    pub fn tr(self: System, marked: []const u8) []const u8 {
        return self.locale.tr(marked);
    }

    /// A number with its noun, as "1 reply" or "2 replies".
    pub fn count(self: System, c: *ui.Context, n: u64, comptime one: []const u8, comptime many: []const u8) []const u8 {
        return if (n == 1) self.t(one) else self.fmt(c, many, .{n});
    }

    /// A day of `Clock.day`, without the year if that is this one.
    pub fn dateText(self: System, c: *ui.Context, day: u64) []const u8 {
        var buf: [14]u8 = undefined;
        // "2026-12-30", as other parts of a program want it.
        const iso = Inbox.formatUtcDate(day, &buf);
        const month = std.fmt.parseInt(usize, iso[5..7], 10) catch 1;
        const number = std.mem.trimStart(u8, iso[8..10], "0");
        const zone = if (self.chat.clock.zone == .utc) " UTC" else "";
        var now_buf: [14]u8 = undefined;
        const is_this_year = self.now_ms > 0 and std.mem.eql(u8, Inbox.formatUtcDate(self.chat.clock.day(self.now_ms), &now_buf)[0..4], iso[0..4]);
        return if (is_this_year)
            c.print("{s} {s}{s}", .{ number, self.tr(months[month - 1]), zone })
        else
            c.print("{s} {s} {s}{s}", .{ number, self.tr(months[month - 1]), iso[0..4], zone });
    }

    /// Like `dateText`, for a day that stands alone.
    pub fn dayText(self: System, c: *ui.Context, day: u64) []const u8 {
        if (self.now_ms > 0) {
            const today = self.chat.clock.day(self.now_ms);
            if (day == today) return self.t("Today");
            if (day + 1 == today) return self.t("Yesterday");
        }
        return self.dateText(c, day);
    }

    /// Whose keys these are depends on the system.
    pub fn keys(self: System, comptime combination: []const u8) []const u8 {
        return shortcuts.label(self.os, combination);
    }

    pub fn apply(self: System, c: *ui.Context) void {
        // The other one is what macOS asks for.
        c.reduced_motion = self.reduced_motion or c.reduce_motion;
        c.theme = self.theme;
        // Without a choice, macOS says when it turns light or dark, and the title bar goes along.
        c.theme_chosen = if (self.follows_system_theme) null else self.theme;
        c.focus_ring = .{ .color = self.theme.text };
    }

    pub fn withCustomization(self: System, cust: ThemeCustomization) System {
        var next = self;
        next.density = cust.density;
        next.font_scale = std.math.clamp(cust.font_scale, 0.85, 1.25);
        next.radius = cust.radius_mode.value();
        next.radius_sm = @round(next.radius * radii.sm / radii.default);
        next.radius_md = @round(next.radius * radii.md / radii.default);
        next.high_contrast = cust.high_contrast;
        next.reduced_motion = cust.reduced_motion;
        next.rtl = cust.rtl;
        next.follows_system_theme = cust.follow_system_theme;
        next.chat = cust.chat;
        next.gap = switch (cust.density) {
            .compact => 12,
            .default => 16,
            .spacious => 20,
        };
        next.control = @round(13.0 * next.font_scale);
        next.title = @round(self.title * next.font_scale);

        if (cust.accent_swatch < accent_swatches.len) {
            if (accent_swatches[cust.accent_swatch].color) |accent| {
                const ink = accent_swatches[cust.accent_swatch].ink;
                next.theme.accent = accent;
                next.theme.accent_text = ink;
                next.theme.accent_hover = accent.mix(ink, 0.14);
            }
        }
        if (cust.palette) |colors| next.paint(colors);
        if (cust.high_contrast) {
            next.strengthen();
        }
        // NanoUI draws its switches with it, and the knob has to show on it.
        while (Palette.contrast(next.theme.success, next.theme.knob) < 3) next.theme.success = next.theme.success.mix(.black, 0.08);
        return next;
    }

    /// The color of a role for its name, moved so that it can be read.
    pub fn roleColor(self: System, color: ?u24) Color {
        return if (color) |rgb| self.against(.hex(rgb), 4.5) else self.theme.text;
    }

    /// Lines get the contrast that WCAG asks of controls, and texts that of its level AAA.
    fn strengthen(self: *System) void {
        const tk = &self.tokens;
        tk.outline_variant = self.against(if (self.theme.dark) .hex(0x6e747e) else .hex(0x52555e), 3);
        tk.outline = self.against(tk.outline, 4.5);
        for ([_]*Color{ &tk.on_surface_variant, &tk.secondary, &tk.success, &tk.warning, &tk.@"error", &tk.info, &tk.mention, &tk.lock }) |color| color.* = self.against(color.*, 7);
        const theme = &self.theme;
        theme.border = tk.outline_variant;
        theme.muted = tk.on_surface_variant;
        theme.success = tk.success;
        theme.warning = tk.warning;
        theme.info = tk.info;
        while (Palette.contrast(theme.track, theme.knob) < 3) theme.track = theme.track.mix(.black, 0.08);
    }

    /// `color`, moved towards the text until it has the contrast `wanted` on every surface.
    fn against(self: System, color: Color, wanted: f32) Color {
        const tk = self.tokens;
        var step: f32 = 0;
        while (step < 1) : (step += 0.05) {
            const next = color.mix(self.theme.text, step);
            for ([_]Color{ self.theme.background, tk.surface_lowest, tk.surface_low, tk.surface, tk.surface_high }) |under| {
                if (Palette.contrast(next, under) < wanted) break;
            } else return next;
        }
        return self.theme.text;
    }

    /// Its colors, for the user to change.
    pub fn palette(self: System) Palette {
        const theme = self.theme;
        var colors: [7]u24 = undefined;
        for (&colors, [_]Color{ theme.background, self.tokens.surface_low, self.tokens.surface, theme.accent, theme.text, theme.muted, theme.border }) |*to, color| to.* = Palette.toHex(color);
        return .{ .colors = colors };
    }

    /// Derives the colors that nobody chooses.
    fn paint(self: *System, colors: Palette) void {
        const background = colors.get(.background);
        const sidebar = colors.get(.sidebar);
        const card = colors.get(.card);
        const accent = colors.get(.accent);
        const ink = Palette.inkOn(accent);
        const text = colors.get(.text);
        const muted = colors.get(.muted);
        const border = colors.get(.border);
        // Statuses need the shades for a dark or a light theme.
        const base = if (Palette.luminance(background) < Palette.luminance(text)) makeMono() else makePaper();
        self.name = "Custom";
        self.theme = base.theme;
        self.tokens = base.tokens;
        const theme = &self.theme;
        const k = &self.tokens;
        k.surface_lowest = background.mix(sidebar, 0.5);
        k.surface_low = sidebar;
        k.surface = card;
        k.surface_high = card.mix(text, 0.05);
        k.surface_highest = card.mix(text, 0.1);
        k.outline = muted;
        k.outline_variant = border;
        k.primary_container = card.mix(accent, 0.2);
        k.on_primary_container = text;
        k.primary_tint = accent;
        k.on_primary_tint = ink;
        k.secondary = muted;
        k.on_surface_variant = muted;
        theme.background = background;
        theme.surface = card;
        theme.surface_hover = k.surface_high;
        theme.border = border;
        theme.muted = muted;
        theme.text = text;
        theme.accent = accent;
        theme.accent_text = ink;
        theme.accent_hover = accent.mix(ink, 0.14);
        theme.track = k.surface_highest;
        theme.knob = if (theme.dark) text else .white;
    }

    /// The size of text of this role, with the text size that the user chose.
    pub fn size(self: System, role: TextRole) f32 {
        return @round(@as(f32, switch (role) {
            .caption => 11,
            .label => 12,
            .body => 13,
            .message => 14,
            .title => 16,
            .heading => 22,
        }) * self.font_scale);
    }

    pub fn heading(self: System, c: *ui.Context, title: []const u8) void {
        ui.text(c, title, .{ .size = self.title, .weight = .bold, .wrap = true });
    }

    pub fn primary(self: System, c: *ui.Context, label: []const u8) bool {
        return ui.button(c, label, .{
            .variant = .primary,
            .width = .fill,
            .size = @max(self.control, 14),
            .focusable = true,
        }).clicked;
    }

    /// The same size as `primary`, for the other choices beside or below it.
    pub fn secondary(self: System, c: *ui.Context, label: []const u8, width: ui.Length) bool {
        const hit = ui.button(c, label, .{ .width = width, .size = @max(self.control, 14), .focusable = true });
        // The button has no option for it, and a label can hold a name that a server chose.
        c.nodes.items[c.nodes.items.len - 1].content.text.style.truncate = .ellipsis;
        return hit.clicked;
    }

    pub fn field(self: System, c: *ui.Context, buf: *ui.TextBuffer, label: []const u8, hint: []const u8, secret: bool) bool {
        const group = ui.div(c).column().wFull().gap(6);
        defer group.end();
        ui.text(c, label, .{ .size = self.size(.label), .weight = .medium, .color = c.theme.text });
        const result = ui.textField(c, buf, .{
            .size = @max(self.control, 13),
            .label = label,
            .placeholder = hint,
            .password = secret,
            .width = .fill,
        });
        return result.submitted;
    }

    /// Secret input with a visibility toggle. The buffer stays a secret to NanoUI while it is
    /// revealed, so it never has an undo history.
    pub fn fieldSecret(self: System, c: *ui.Context, buf: *ui.TextBuffer, label: []const u8, hint: []const u8, revealed: *bool) bool {
        const group = ui.div(c).column().wFull().gap(6);
        defer group.end();
        {
            const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            defer top.end();
            ui.text(c, label, .{ .size = self.size(.label), .weight = .medium, .color = c.theme.text });
            ui.key(c, "secret-toggle");
            const reveal = ui.div(c).h(space.target_min).px(5).center().rounded(self.radius_sm).hover(self.tokens.surface_high).control();
            const hit = c.interact(reveal.index, .{ .focusable = true });
            c.addA11y(reveal.index, .button, if (revealed.*) self.t("Hide password") else self.t("Show password"), "", false, true);
            ui.text(c, if (revealed.*) self.t("Hide") else self.t("Show"), .{ .size = self.size(.caption), .weight = .medium, .color = self.tokens.on_surface_variant });
            reveal.end();
            if (hit.clicked) {
                revealed.* = !revealed.*;
                c.changed = true;
            }
        }
        const result = ui.textField(c, buf, .{
            .size = @max(self.control, 13),
            .label = label,
            .placeholder = hint,
            .password = !revealed.*,
            .width = .fill,
        });
        return result.submitted;
    }
};

fn semanticTokens(dark: bool) struct {
    success: Color,
    on_success: Color,
    success_container: Color,
    on_success_container: Color,
    warning: Color,
    on_warning: Color,
    warning_container: Color,
    on_warning_container: Color,
    @"error": Color,
    /// What `on_error` is drawn on. `error` itself is for text, which needs a lighter red in the dark.
    error_fill: Color,
    on_error: Color,
    error_container: Color,
    on_error_container: Color,
    info: Color,
    on_info: Color,
    mention: Color,
    on_mention: Color,
    lock: Color,
} {
    if (dark) return .{
        .success = .hex(0x2e9e6b),
        .on_success = .hex(0x252525),
        .success_container = .hex(0x133827),
        .on_success_container = .hex(0x8fe3b8),
        .warning = .hex(0xd9822b),
        .on_warning = .hex(0x1a1207),
        .warning_container = .hex(0x3d260a),
        .on_warning_container = .hex(0xffd29d),
        .@"error" = .hex(0xe66161),
        .error_fill = .hex(0xc93a3a),
        .on_error = .white,
        .error_container = .hex(0x421515),
        .on_error_container = .hex(0xffb4ab),
        .info = .hex(0x4d8bff),
        .on_info = .hex(0x091733),
        .mention = .hex(0xe36363),
        .on_mention = .hex(0x1b1b1b),
        .lock = .hex(0xe5b93c),
    };
    return .{
        .success = .hex(0x197147),
        .on_success = .white,
        .success_container = .hex(0xdff4e8),
        .on_success_container = .hex(0x124d31),
        .warning = .hex(0x96510f),
        .on_warning = .white,
        .warning_container = .hex(0xfaecd9),
        .on_warning_container = .hex(0x5c3408),
        .@"error" = .hex(0xb53232),
        .error_fill = .hex(0xb53232),
        .on_error = .white,
        .error_container = .hex(0xfbe3e3),
        .on_error_container = .hex(0x6e1a1a),
        .info = .hex(0x1f57d6),
        .on_info = .white,
        .mention = .hex(0xb33535),
        .on_mention = .white,
        .lock = .hex(0x8a6600),
    };
}

fn makeMono() System {
    const s = semanticTokens(true);
    const tokens: Tokens = .{
        .surface_lowest = .hex(0x0a0b0d),
        .surface_low = .hex(0x141518),
        .surface = .hex(0x1a1c20),
        .surface_high = .hex(0x22252b),
        .surface_highest = .hex(0x2b2f37),
        .outline = .hex(0x6e747e),
        .outline_variant = .hex(0x2a2d33),
        .primary_container = .hex(0x2a2d34),
        .on_primary_container = .hex(0xf2f3f5),
        .primary_tint = .hex(0xf2f3f5),
        .on_primary_tint = .hex(0x0e0f11),
        .secondary = .hex(0xa0a4ad),
        .on_surface_variant = .hex(0x9ca1aa),
        .success = s.success,
        .on_success = s.on_success,
        .success_container = s.success_container,
        .on_success_container = s.on_success_container,
        .warning = s.warning,
        .on_warning = s.on_warning,
        .warning_container = s.warning_container,
        .on_warning_container = s.on_warning_container,
        .@"error" = s.@"error",
        .error_fill = s.error_fill,
        .on_error = s.on_error,
        .error_container = s.error_container,
        .on_error_container = s.on_error_container,
        .info = s.info,
        .on_info = s.on_info,
        .mention = s.mention,
        .on_mention = s.on_mention,
        .lock = s.lock,
    };
    return .{
        .name = "Mono",
        .tokens = tokens,
        .radius = radii.default,
        .title = 28,
        .theme = .{
            .dark = true,
            .background = .hex(0x0e0f11),
            .surface = tokens.surface,
            .surface_hover = tokens.surface_high,
            .border = tokens.outline_variant,
            .muted = tokens.on_surface_variant,
            .text = .hex(0xf2f3f5),
            .accent = .hex(0xf2f3f5),
            .accent_hover = .hex(0xd6d8de),
            .accent_text = .hex(0x0e0f11),
            .track = tokens.surface_highest,
            .knob = .hex(0xf2f3f5),
            .danger = s.error_fill,
            .danger_text = s.on_error,
            .success = s.success,
            .warning = s.warning,
            .info = s.info,
            .shadow = .transparent,
        },
    };
}

fn makePaper() System {
    const s = semanticTokens(false);
    const tokens: Tokens = .{
        .surface_lowest = .hex(0xffffff),
        .surface_low = .hex(0xf1f0ec),
        .surface = .hex(0xeae9e4),
        .surface_high = .hex(0xe2e0da),
        .surface_highest = .hex(0xd8d6cf),
        .outline = .hex(0x767982),
        .outline_variant = .hex(0xdcdad3),
        .primary_container = .hex(0xe6e5e0),
        .on_primary_container = .hex(0x18191d),
        .primary_tint = .hex(0x18191d),
        .on_primary_tint = .hex(0xffffff),
        .secondary = .hex(0x52555e),
        .on_surface_variant = .hex(0x5a5d66),
        .success = s.success,
        .on_success = s.on_success,
        .success_container = s.success_container,
        .on_success_container = s.on_success_container,
        .warning = s.warning,
        .on_warning = s.on_warning,
        .warning_container = s.warning_container,
        .on_warning_container = s.on_warning_container,
        .@"error" = s.@"error",
        .error_fill = s.error_fill,
        .on_error = s.on_error,
        .error_container = s.error_container,
        .on_error_container = s.on_error_container,
        .info = s.info,
        .on_info = s.on_info,
        .mention = s.mention,
        .on_mention = s.on_mention,
        .lock = s.lock,
    };
    return .{
        .name = "Paper",
        .tokens = tokens,
        .gap = 16,
        .radius = radii.default,
        .title = 28,
        .theme = .{
            .dark = false,
            .background = .hex(0xf7f6f3),
            .surface = tokens.surface_lowest,
            .surface_hover = tokens.surface,
            .border = tokens.outline_variant,
            .muted = tokens.on_surface_variant,
            .text = .hex(0x18191d),
            .accent = .hex(0x18191d),
            .accent_hover = .hex(0x2a2c32),
            .accent_text = .hex(0xffffff),
            .track = tokens.surface_highest,
            .knob = .white,
            .danger = s.error_fill,
            .danger_text = s.on_error,
            .success = s.success,
            .warning = s.warning,
            .info = s.info,
            .shadow = .transparent,
        },
    };
}

fn makeCobalt() System {
    const s = semanticTokens(true);
    const tokens: Tokens = .{
        .surface_lowest = .hex(0x0c0e15),
        .surface_low = .hex(0x151822),
        .surface = .hex(0x191b23),
        .surface_high = .hex(0x1e2230),
        .surface_highest = .hex(0x272c3e),
        .outline = .hex(0x6e747e),
        .outline_variant = .hex(0x2c3142),
        .primary_container = .hex(0x1a2847),
        .on_primary_container = .hex(0xb1c5ff),
        .primary_tint = .hex(0xb1c5ff),
        .on_primary_tint = .hex(0x002c72),
        .secondary = .hex(0x9ca4b8),
        .on_surface_variant = .hex(0x9ca4b8),
        .success = s.success,
        .on_success = s.on_success,
        .success_container = s.success_container,
        .on_success_container = s.on_success_container,
        .warning = s.warning,
        .on_warning = s.on_warning,
        .warning_container = s.warning_container,
        .on_warning_container = s.on_warning_container,
        .@"error" = s.@"error",
        .error_fill = s.error_fill,
        .on_error = s.on_error,
        .error_container = s.error_container,
        .on_error_container = s.on_error_container,
        .info = s.info,
        .on_info = s.on_info,
        .mention = s.mention,
        .on_mention = s.on_mention,
        .lock = s.lock,
    };
    return .{
        .name = "Cobalt",
        .tokens = tokens,
        .gap = 16,
        .radius = radii.default,
        .title = 28,
        .theme = .{
            .dark = true,
            .background = .hex(0x11131b),
            .surface = tokens.surface,
            .surface_hover = tokens.surface_high,
            .border = tokens.outline_variant,
            .muted = tokens.on_surface_variant,
            .text = .hex(0xe1e2ed),
            .accent = .hex(0x2f6fed),
            .accent_hover = .hex(0x4780f5),
            .accent_text = .white,
            .track = tokens.surface_highest,
            .knob = .hex(0xe1e2ed),
            .danger = s.error_fill,
            .danger_text = s.on_error,
            .success = s.success,
            .warning = s.warning,
            .info = s.info,
            .shadow = .transparent,
        },
    };
}

pub const presets = [_]System{
    makeMono(),
    makePaper(),
    makeCobalt(),
};

pub const Icon = enum {
    home,
    spaces,
    forum,
    threads,
    info,
    star,
    bell,
    plus,
    settings,
    contrast,
    search,
    tag,
    lock,
    pin,
    panel_left,
    panel_right,
    send,
    paperclip,
    microphone,
    stop,
    code,
    close,
    menu,
    wifi_off,
    cloud_off,
    warning,
    check_circle,
    inbox,
    folder,
    image,
    file_text,
    users,
    chevron_left,
    arrow_left,
    palette,
    shield,
    keyboard,
    eye_off,
    smile,
    reply,
    forward,
    edit,
    more,
    copy,
    link,
    trash,
    download,
    id,
    chevron_right,
    chevron_up,
    chevron_down,
    message_plus,
    log_out,
    monitor,
    chart,
    map_pin,
    phone,
    phone_off,
    video,
    video_off,
    microphone_off,
    pause,
    play,
    expand,
    speaker,
    bell_off,
    star_filled,
    user_plus,
    pin_off,
    go_to,
    mail,
    arrow_down,
    arrow_right,
    compass,
    bug,
    flag,
    filter,
    rows,
    /// A person's place in the room, up or down.
    user_minus,
    crown,
    bolt,
    heart,
    flame,

    fn svgBytes(self: Icon) []const u8 {
        return switch (self) {
            .mail =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="2"/><polyline points="3 7 12 13 21 7"/></svg>
            ,
            .arrow_down =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><line x1="12" y1="5" x2="12" y2="19"/><polyline points="6 13 12 19 18 13"/></svg>
            ,
            .arrow_right =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><line x1="5" y1="12" x2="19" y2="12"/><polyline points="13 6 19 12 13 18"/></svg>
            ,
            .compass =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><polygon points="15.5 8.5 13.5 13.5 8.5 15.5 10.5 10.5 15.5 8.5"/></svg>
            ,
            .bug =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="8" y="7" width="8" height="13" rx="4"/><line x1="12" y1="11" x2="12" y2="20"/><path d="M9 7a3 3 0 0 1 6 0"/><line x1="4" y1="13" x2="8" y2="13"/><line x1="16" y1="13" x2="20" y2="13"/><line x1="5" y1="7" x2="8" y2="10"/><line x1="19" y1="7" x2="16" y2="10"/><line x1="5" y1="20" x2="8" y2="17"/><line x1="19" y1="20" x2="16" y2="17"/></svg>
            ,
            .flag =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M5 21V4"/><path d="M5 4h12l-2 4 2 4H5"/></svg>
            ,
            .filter =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><line x1="4" y1="7" x2="20" y2="7"/><line x1="7" y1="12" x2="17" y2="12"/><line x1="10" y1="17" x2="14" y2="17"/></svg>
            ,
            .user_minus =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><line x1="22" y1="11" x2="16" y2="11"/></svg>
            ,
            .crown =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M3 18h18l-2-11-4.5 4.5L12 5l-2.5 6.5L5 7z"/><line x1="4" y1="21" x2="20" y2="21"/></svg>
            ,
            .bolt =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></svg>
            ,
            .heart =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 20.5s-7-4.5-9-9a5.2 5.2 0 0 1 9-4.2A5.2 5.2 0 0 1 21 11.5c-2 4.5-9 9-9 9z"/></svg>
            ,
            .flame =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3c.5 3.5-2 5.5-2 8.5a4 4 0 0 0 8 0c0-3.5-2.5-6-6-8.5z"/><path d="M8.5 10.5C6.5 12 6 14 6 15.5a6 6 0 0 0 12 0"/></svg>
            ,
            .star_filled =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polygon points="12 2 15.1 8.3 22 9.3 17 14.1 18.2 21 12 17.7 5.8 21 7 14.1 2 9.3 8.9 8.3 12 2" fill="currentColor"/></svg>
            ,
            .user_plus =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><line x1="19" y1="8" x2="19" y2="14"/><line x1="22" y1="11" x2="16" y2="11"/></svg>
            ,
            .pin_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 17v5"/><path d="M9 3h6l-1 6 3 3v2H7v-2l3-3-1-6z"/><line x1="3" y1="3" x2="21" y2="21"/></svg>
            ,
            .go_to =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><line x1="7" y1="17" x2="17" y2="7"/><polyline points="8 7 17 7 17 16"/></svg>
            ,
            .code =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><polyline points="16 18 22 12 16 6"/><polyline points="8 6 2 12 8 18"/></svg>
            ,
            .home =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M3 10.5L12 3l9 7.5"/><path d="M5 9.5V20a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1V9.5"/><path d="M9 21v-6h6v6"/></svg>
            ,
            .spaces =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 12 12 17 22 12"/><polyline points="2 17 12 22 22 17"/></svg>
            ,
            .forum =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15a2 2 0 0 1-2 2H8l-5 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/></svg>
            ,
            .threads =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M14 9a2 2 0 0 1-2 2H6l-4 4V4a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2z"/><path d="M18 9h2a2 2 0 0 1 2 2v11l-4-4h-6a2 2 0 0 1-2-2v-1"/></svg>
            ,
            .info =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><line x1="12" y1="16" x2="12" y2="12"/><line x1="12" y1="8" x2="12.01" y2="8"/></svg>
            ,
            .star =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polygon points="12 2 15.1 8.3 22 9.3 17 14.1 18.2 21 12 17.7 5.8 21 7 14.1 2 9.3 8.9 8.3 12 2"/></svg>
            ,
            .bell =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M18 8a6 6 0 0 0-12 0c0 7-3 9-3 9h18s-3-2-3-9"/><path d="M13.73 21a2 2 0 0 1-3.46 0"/></svg>
            ,
            .plus =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>
            ,
            .settings =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9c.26.6.85 1 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/></svg>
            ,
            .contrast =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="9"/><path d="M12 3a9 9 0 0 1 0 18z" fill="currentColor"/></svg>
            ,
            .search =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><line x1="20" y1="20" x2="16.2" y2="16.2"/></svg>
            ,
            .tag =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"><line x1="4" y1="9" x2="20" y2="9"/><line x1="4" y1="15" x2="20" y2="15"/><line x1="10" y1="3" x2="8" y2="21"/><line x1="16" y1="3" x2="14" y2="21"/></svg>
            ,
            .lock =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/></svg>
            ,
            .map_pin =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 21s-7-6.2-7-11.5a7 7 0 0 1 14 0C19 14.8 12 21 12 21z"/><circle cx="12" cy="9.5" r="2.5"/></svg>
            ,
            .pin =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 17v5"/><path d="M9 3h6l-1 6 3 3v2H7v-2l3-3-1-6z"/></svg>
            ,
            .panel_left =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="2"/><line x1="9" y1="4" x2="9" y2="20"/></svg>
            ,
            .panel_right =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="2"/><line x1="15" y1="4" x2="15" y2="20"/></svg>
            ,
            .send =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M22 2L11 13"/><path d="M22 2l-7 20-4-9-9-4 20-7z"/></svg>
            ,
            .paperclip =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M21.44 11.05l-9.19 9.19a6 6 0 0 1-8.49-8.49l9.19-9.19a4 4 0 0 1 5.66 5.66l-9.2 9.19a2 2 0 0 1-2.83-2.83l8.49-8.48"/></svg>
            ,
            .microphone =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="2" width="6" height="12" rx="3"/><path d="M5 11a7 7 0 0 0 14 0"/><line x1="12" y1="18" x2="12" y2="22"/></svg>
            ,
            .stop =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="6" width="12" height="12" rx="1.5" fill="currentColor"/></svg>
            ,
            .close =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>
            ,
            .menu =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><line x1="4" y1="6" x2="20" y2="6"/><line x1="4" y1="12" x2="20" y2="12"/><line x1="4" y1="18" x2="20" y2="18"/></svg>
            ,
            .wifi_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><line x1="2" y1="2" x2="22" y2="22"/><path d="M8.5 16.5a5 5 0 0 1 7 0"/><path d="M5 12.85a10 10 0 0 1 5.17-2.69"/><path d="M16.72 11.06A10.94 10.94 0 0 1 19 12.55"/><circle cx="12" cy="20" r="1" fill="currentColor"/></svg>
            ,
            .cloud_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M22.61 16.95A5 5 0 0 0 18 10h-1.26a8 8 0 0 0-7.05-6"/><path d="M5 5a8 8 0 0 0 4 15h9a5 5 0 0 0 1.7-.3"/><line x1="1" y1="1" x2="23" y2="23"/></svg>
            ,
            .warning =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M10.29 3.86L1.82 18a2 2 0 0 0 1.71 3h16.94a2 2 0 0 0 1.71-3L13.71 3.86a2 2 0 0 0-3.42 0z"/><line x1="12" y1="9" x2="12" y2="13"/><line x1="12" y1="17" x2="12.01" y2="17"/></svg>
            ,
            .check_circle =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><polyline points="8.5 12.5 11 15 16 9.5"/></svg>
            ,
            .inbox =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="22 12 16 12 14 15 10 15 8 12 2 12"/><path d="M5.45 5.11L2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z"/></svg>
            ,
            .folder =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/></svg>
            ,
            .image =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="3" width="18" height="18" rx="2"/><circle cx="8.5" cy="8.5" r="1.5"/><polyline points="21 15 16 10 5 21"/></svg>
            ,
            .file_text =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/><line x1="8" y1="13" x2="16" y2="13"/><line x1="8" y1="17" x2="14" y2="17"/></svg>
            ,
            .users =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M17 21v-2a4 4 0 0 0-4-4H5a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M23 21v-2a4 4 0 0 0-3-3.87"/><path d="M16 3.13a4 4 0 0 1 0 7.75"/></svg>
            ,
            .chevron_left =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="15 18 9 12 15 6"/></svg>
            ,
            .arrow_left =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><line x1="19" y1="12" x2="5" y2="12"/><polyline points="12 19 5 12 12 5"/></svg>
            ,
            .palette =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="13.5" cy="6.5" r="0.8" fill="currentColor"/><circle cx="17.5" cy="10.5" r="0.8" fill="currentColor"/><circle cx="8.5" cy="7.5" r="0.8" fill="currentColor"/><circle cx="6.5" cy="12.5" r="0.8" fill="currentColor"/><path d="M12 2C6.5 2 2 6.5 2 12s4.5 10 10 10c.93 0 1.5-.75 1.5-1.5 0-.39-.15-.74-.39-1.01-.23-.26-.38-.61-.38-.99 0-.83.67-1.5 1.5-1.5H16c3.31 0 6-2.69 6-6 0-4.96-4.49-9-10-9z"/></svg>
            ,
            .shield =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg>
            ,
            .keyboard =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="5" width="20" height="14" rx="2"/><line x1="6" y1="9" x2="6.01" y2="9"/><line x1="10" y1="9" x2="10.01" y2="9"/><line x1="14" y1="9" x2="14.01" y2="9"/><line x1="18" y1="9" x2="18.01" y2="9"/><line x1="7" y1="15" x2="17" y2="15"/></svg>
            ,
            .eye_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94"/><path d="M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19"/><line x1="1" y1="1" x2="23" y2="23"/></svg>
            ,
            .smile =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M8 14s1.5 2 4 2 4-2 4-2"/><line x1="9" y1="9" x2="9" y2="10"/><line x1="15" y1="9" x2="15" y2="10"/></svg>
            ,
            .reply =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M9 14L4 9l5-5"/><path d="M4 9h10a6 6 0 0 1 6 6v5"/></svg>
            ,
            .forward =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M15 14l5-5-5-5"/><path d="M20 9H10a6 6 0 0 0-6 6v5"/></svg>
            ,
            .edit =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 20h4L19 9l-4-4L4 16z"/><line x1="13" y1="7" x2="17" y2="11"/></svg>
            ,
            .rows =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 6h16M4 10h16M4 14h16M4 18h16"/></svg>
            ,
            .more =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="5" cy="12" r="1"/><circle cx="12" cy="12" r="1"/><circle cx="19" cy="12" r="1"/></svg>
            ,
            .copy =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="12" height="12" rx="2"/><path d="M5 15H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h10a1 1 0 0 1 1 1v1"/></svg>
            ,
            .link =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M10 13a5 5 0 0 0 7.5.5l3-3a5 5 0 0 0-7-7l-1.7 1.7"/><path d="M14 11a5 5 0 0 0-7.5-.5l-3 3a5 5 0 0 0 7 7l1.7-1.7"/></svg>
            ,
            .trash =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 7h16"/><path d="M9 7V4h6v3"/><path d="M6 7l1 13h10l1-13"/><line x1="10" y1="11" x2="10" y2="16"/><line x1="14" y1="11" x2="14" y2="16"/></svg>
            ,
            .download =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><line x1="12" y1="4" x2="12" y2="15"/><polyline points="7 10.500 12 15.500 17 10.500"/><path d="M4 16v4h16v-4"/></svg>
            ,
            .id =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="2"/><line x1="8" y1="9.500" x2="8" y2="14.500"/><path d="M12 9.500h2a2.500 2.500 0 0 1 0 5h-2z"/></svg>
            ,
            .chevron_right =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="9 6 15 12 9 18"/></svg>
            ,
            .chevron_up =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="6 15 12 9 18 15"/></svg>
            ,
            .chevron_down =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="6 9 12 15 18 9"/></svg>
            ,
            .message_plus =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15a2 2 0 0 1-2 2H8l-5 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/><line x1="12" y1="7" x2="12" y2="13"/><line x1="9" y1="10" x2="15" y2="10"/></svg>
            ,
            .log_out =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/></svg>
            ,
            .chart =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M5 20v-6"/><path d="M12 20V4"/><path d="M19 20V10"/></svg>
            ,
            .phone =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M22 16.9v3a2 2 0 0 1-2.2 2 19.8 19.8 0 0 1-8.6-3.1 19.5 19.5 0 0 1-6-6A19.8 19.8 0 0 1 2.1 4.2 2 2 0 0 1 4.1 2h3a2 2 0 0 1 2 1.7c.1 1 .4 1.9.7 2.8a2 2 0 0 1-.5 2.1L8.1 9.9a16 16 0 0 0 6 6l1.3-1.3a2 2 0 0 1 2.1-.4c.9.3 1.8.6 2.8.7a2 2 0 0 1 1.7 2z"/></svg>
            ,
            .phone_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M3.5 15.5c-1-1-1.500-2.500-1-4C6 7 18 7 21.500 11.500c.5 1.500 0 3-1 4l-3.500-1.500v-3a14 14 0 0 0-10 0v3z"/></svg>
            ,
            .video =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="6" width="13" height="12" rx="2"/><path d="M15 11l7-4v10l-7-4z"/></svg>
            ,
            .video_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="6" width="13" height="12" rx="2"/><path d="M15 11l7-4v10l-7-4z"/><line x1="2" y1="2" x2="22" y2="22"/></svg>
            ,
            .microphone_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="2" width="6" height="12" rx="3"/><path d="M5 11a7 7 0 0 0 14 0"/><line x1="12" y1="18" x2="12" y2="22"/><line x1="2" y1="2" x2="22" y2="22"/></svg>
            ,
            .pause =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="4" width="4" height="16" rx="1"/><rect x="14" y="4" width="4" height="16" rx="1"/></svg>
            ,
            .play =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polygon points="6 4 20 12 6 20 6 4"/></svg>
            ,
            .expand =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="15 3 21 3 21 9"/><polyline points="9 21 3 21 3 15"/><line x1="21" y1="3" x2="14" y2="10"/><line x1="3" y1="21" x2="10" y2="14"/></svg>
            ,
            .speaker =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5"/><path d="M15.500 8.500a5 5 0 0 1 0 7"/><path d="M18.500 5.500a9 9 0 0 1 0 13"/></svg>
            ,
            .bell_off =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M18 8a6 6 0 0 0-12 0c0 7-3 9-3 9h18s-3-2-3-9"/><path d="M13.73 21a2 2 0 0 1-3.46 0"/><line x1="2" y1="2" x2="22" y2="22"/></svg>
            ,
            .monitor =>
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8"/><path d="M12 16v4"/></svg>
            ,
        };
    }
};

pub fn icon(c: *ui.Context, kind: Icon, size: f32, color: Color) void {
    _ = ui.svg(c, .{
        .key = @tagName(kind),
        .bytes = kind.svgBytes(),
        .size = size,
        .color = color,
    });
}

/// Marks something encrypted, without the word. What is not encrypted has no mark.
pub fn lock(c: *ui.Context, sys: System, size: f32) void {
    const box = ui.div(c);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .image, .label = sys.t("Encrypted") });
    icon(c, .lock, size, sys.tokens.lock);
}

/// The `lock`, or `other` for what is not encrypted.
pub fn lockOr(c: *ui.Context, sys: System, encrypted: bool, other: Icon, size: f32) void {
    if (encrypted) lock(c, sys, size) else icon(c, other, size, sys.tokens.on_surface_variant);
}

/// What stands before the name of a room without a picture.
pub fn roomIcon(c: *ui.Context, sys: System, encrypted: bool, is_call: bool, size: f32) void {
    if (is_call) RtcRoomBadge.mark(c, sys, size) else lockOr(c, sys, encrypted, .tag, size);
}

pub const marked_label = "Marked as unread";

/// Tells that the user marked a room as unread. The button it is in has to say so too.
pub fn unreadDot(c: *ui.Context, sys: System) void {
    const dot = ui.div(c).size(9, 9).roundedFull().bg(sys.theme.accent);
    dot.end();
}

/// For a finished `row` that is one button and has a plain lock icon in it: a `lock` would be an
/// element of its own, and the row no button anymore for screen readers. The same goes for the dots.
pub fn describeRoom(c: *ui.Context, sys: System, row: ui.Div, encrypted: bool, marked: bool, selected: bool, presence: ?[]const u8, is_call: bool) void {
    if (!encrypted and !marked and !selected and presence == null and !is_call) return;
    const label = ui.access.textOf(c, c.alloc(), row.index) catch return;
    ui.access.describe(c, row.index, .{ .role = .button, .label = c.print("{s}{s}{s}{s}{s}{s}", .{ label, if (is_call) c.print(", {s}", .{sys.t("Voice and video room")}) else "", if (presence != null) ", " else "", presence orelse "", if (marked) sys.t(", " ++ marked_label) else "", if (encrypted) sys.t(", Encrypted") else "" }), .selected = selected });
}

pub fn hLine(c: *ui.Context, color: Color) void {
    ui.div(c).wFull().h(1).bg(color).end();
}

pub fn vLine(c: *ui.Context, color: Color) void {
    ui.div(c).w(1).hFull().bg(color).end();
}

pub fn link(c: *ui.Context, sys: System, label: []const u8) bool {
    return ui.button(c, label, .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked;
}

/// A link in a line of text, without space of its own.
pub fn textLink(c: *ui.Context, sys: System, label: []const u8, role: TextRole) bool {
    ui.key(c, label);
    const box = ui.div(c).h(space.target_min).row().itemsCenter().rounded(sys.radius_sm).control();
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .link, .label = label });
    const it = c.interact(box.index, .{ .focusable = true });
    ui.text(c, label, .{ .size = sys.size(role), .weight = .medium, .color = if (it.hovered) c.theme.muted else c.theme.text });
    return it.clicked;
}

pub fn brand(c: *ui.Context) void {
    const row = ui.div(c).row().itemsCenter().gap(9);
    defer row.end();
    const cv = ui.canvas(c, .{ .width = .{ .px = 24 }, .height = .{ .px = 22 } });
    for (0..3) |i| {
        const x: f32 = @floatFromInt(i * 7);
        cv.line(.{ .x = x + 2, .y = 18 }, .{ .x = x + 8, .y = 4 }, .{ .width = 4, .color = c.theme.text });
    }
    ui.text(c, "Zatrix", .{ .weight = .bold, .size = 18 });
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

pub fn badge(c: *ui.Context, sys: System, label: []const u8, bg: Color, fg: Color, border_color: ?Color) void {
    var box = ui.div(c).px(6).py(2).rounded(sys.radius_sm).bg(bg).center();
    if (border_color) |b| box = box.border(b).borderW(1);
    defer box.end();
    ui.text(c, label, .{ .size = sys.size(.caption), .weight = .semibold, .color = fg });
}

pub fn toneColors(sys: System, tone: Tone) struct { bg: Color, fg: Color, border: Color, solid: Color, on_solid: Color } {
    const tk = sys.tokens;
    return switch (tone) {
        .neutral => .{ .bg = tk.surface_high, .fg = sys.theme.text, .border = tk.outline_variant, .solid = sys.theme.accent, .on_solid = sys.theme.accent_text },
        .info => .{ .bg = tk.surface_high, .fg = tk.info, .border = tk.info, .solid = tk.info, .on_solid = tk.on_info },
        .success => .{ .bg = tk.success_container, .fg = tk.on_success_container, .border = tk.success, .solid = tk.success, .on_solid = tk.on_success },
        .warning => .{ .bg = tk.warning_container, .fg = tk.on_warning_container, .border = tk.warning, .solid = tk.warning, .on_solid = tk.on_warning },
        .danger => .{ .bg = tk.error_container, .fg = tk.on_error_container, .border = tk.@"error", .solid = tk.error_fill, .on_solid = tk.on_error },
    };
}

pub fn statusChip(c: *ui.Context, sys: System, label: []const u8, tone: Tone) void {
    const tc = toneColors(sys, tone);
    badge(c, sys, label, tc.bg, tc.fg, tc.border);
}

/// The mark of a choice of one, in a control that says so itself.
pub fn radio(c: *ui.Context, sys: System, on: bool) void {
    const box = ui.div(c).size(16, 16).roundedFull().center().border(if (on) sys.theme.accent else sys.tokens.outline).borderW(if (on) 2 else 1);
    if (on) ui.div(c).size(8, 8).roundedFull().bg(sys.theme.accent).end();
    box.end();
}

/// The mark of a choice of several.
pub fn checkMark(c: *ui.Context, sys: System, on: bool) void {
    const box = ui.div(c).size(18, 18).rounded(5).center().border(if (on) sys.theme.accent else sys.tokens.outline).borderW(1).bg(if (on) sys.theme.accent else sys.tokens.surface);
    if (on) ui.text(c, "✓", .{ .size = sys.size(.label), .weight = .bold, .color = sys.theme.accent_text });
    box.end();
}

pub fn statusBanner(
    c: *ui.Context,
    sys: System,
    icon_kind: Icon,
    message: []const u8,
    action_label: ?[]const u8,
    tone: Tone,
) bool {
    const tc = toneColors(sys, tone);
    const wrap = ui.div(c).column().wFull();
    defer wrap.end();
    const bar = ui.div(c).row().wFull().itemsCenter().gap(10).px(16).py(7).bg(tc.bg);
    icon(c, icon_kind, 15, tc.fg);
    ui.text(c, message, .{ .size = sys.size(.label), .weight = .medium, .color = tc.fg, .wrap = true });
    ui.spacer(c);
    var acted = false;
    if (action_label) |lbl| {
        const btn = ui.div(c).px(10).py(6).rounded(sys.radius_sm).bg(tc.solid).center().hover(tc.solid.mix(tc.on_solid, 0.14)).control();
        ui.text(c, lbl, .{ .size = sys.size(.caption), .weight = .semibold, .color = tc.on_solid });
        btn.end();
        if (c.interact(btn.index, .{ .focusable = true }).clicked) acted = true;
    }
    bar.end();
    hLine(c, tc.border);
    return acted;
}

pub fn kbdTag(c: *ui.Context, sys: System, shortcut: []const u8) void {
    const box = ui.div(c).px(6).py(2).rounded(sys.radius_sm).bg(sys.tokens.surface).border(sys.tokens.outline_variant).borderW(1).center();
    defer box.end();
    ui.text(c, shortcut, .{ .size = sys.size(.caption), .weight = .medium, .color = sys.tokens.on_surface_variant });
}

/// Warns of a message whose sender or text cannot be trusted.
pub fn trustChip(c: *ui.Context, sys: System, m: Inbox.Message) void {
    if (m.encrypted and m.decrypted and m.trust_state != .verified and m.trust_state != .none) {
        const label = switch (m.trust_state) {
            .identity_changed => sys.t("Identity changed"),
            .mismatched_sender => sys.t("Sender does not match"),
            .unauthenticated_key => sys.t("Backup key"),
            else => sys.t("Unverified"),
        };
        statusChip(c, sys, label, if (m.trust_state == .identity_changed or m.trust_state == .mismatched_sender) .danger else .warning);
    } else if (m.encrypted and !m.decrypted and m.decrypt_error != null) {
        statusChip(c, sys, sys.t("Unable to decrypt"), .warning);
    }
}

pub fn tabButton(c: *ui.Context, key_str: []const u8, label: []const u8, active: bool, sys: System) bool {
    ui.key(c, key_str);
    const bg = if (active) sys.tokens.surface_high else sys.tokens.surface_lowest.alpha(0);
    const fg = if (active) sys.theme.text else sys.tokens.on_surface_variant;
    const box = ui.div(c).h(26).px(7).rounded(sys.radius_sm).bg(bg).center().hover(sys.tokens.surface_high).control();
    ui.text(c, label, .{ .size = sys.size(.label), .weight = if (active) .medium else .regular, .color = fg });
    box.end();
    ui.access.describe(c, box.index, .{ .role = .tab, .label = label, .selected = active });
    return c.interact(box.index, .{ .focusable = true }).clicked;
}

/// Adds the keys of `action` to the tooltip of the button that was drawn as the node `index`.
pub fn tipKeys(c: *ui.Context, sys: System, index: usize, label: []const u8, action: shortcuts.Action) void {
    if (index >= c.nodes.items.len) return;
    _ = (ui.Div{ .c = c, .index = @intCast(index) }).tooltip(c.print("{s} ({s})", .{ label, action.keys(sys.os) }), .{});
}

pub fn iconButton(c: *ui.Context, key_str: []const u8, kind: Icon, active: bool, sys: System, help_text: ?[]const u8) bool {
    return tintedButton(c, key_str, kind, active, sys, help_text, if (active) sys.theme.text else sys.tokens.on_surface_variant);
}

/// An `iconButton` whose icon has a color of its own.
pub fn tintedButton(c: *ui.Context, key_str: []const u8, kind: Icon, active: bool, sys: System, help_text: ?[]const u8, color: Color) bool {
    return sizedButton(c, key_str, kind, active, sys, help_text, color, 30);
}

/// A small `iconButton`, for the end of a row.
pub fn rowButton(c: *ui.Context, key_str: []const u8, kind: Icon, sys: System, label: []const u8) bool {
    return sizedButton(c, key_str, kind, false, sys, label, sys.tokens.on_surface_variant, 24);
}

fn sizedButton(c: *ui.Context, key_str: []const u8, kind: Icon, active: bool, sys: System, help_text: ?[]const u8, color: Color, side: f32) bool {
    ui.key(c, key_str);
    const bg = if (active) sys.tokens.surface_high else sys.tokens.surface_lowest.alpha(0);
    var box = ui.div(c).size(side, side).rounded(sys.radius).bg(bg).center().hover(if (side < 30) sys.tokens.surface_highest else sys.tokens.surface_high).control();
    if (active) box = box.border(sys.tokens.outline_variant).borderW(1);
    if (help_text) |tip| {
        box = box.tooltip(tip, .{});
        ui.access.describe(c, box.index, .{ .role = .button, .label = tip, .selected = active });
    }
    const it = c.interact(box.index, .{ .focusable = true });
    icon(c, kind, if (side < 30) 14 else 16, color);
    box.end();
    if (it.clicked) c.changed = true;
    return it.clicked;
}

pub const ActionButton = struct {
    style: enum { primary, secondary, danger } = .secondary,
    /// Only the icon is drawn, and the label is its tooltip.
    icon_only: bool = false,
    /// Shares the free width of its row with the others that do.
    grow: bool = false,
    /// It is on now.
    active: bool = false,
    enabled: bool = true,
};

/// A button with an icon before its label, for a row of actions. All of them are as high.
pub fn actionButton(c: *ui.Context, sys: System, key: []const u8, kind: Icon, label: []const u8, options: ActionButton) bool {
    const tk = sys.tokens;
    const theme = sys.theme;
    const bg: Color, const fg: Color = switch (options.style) {
        .primary => .{ theme.accent, theme.accent_text },
        .danger => .{ tk.error_fill, tk.on_error },
        .secondary => .{ if (options.active) tk.surface_highest else tk.surface, theme.text },
    };
    ui.key(c, key);
    var box = ui.div(c).row().h(36).center().gap(7).rounded(sys.radius).bg(bg).hover(bg.mix(fg, 0.12)).control();
    box = if (options.icon_only) box.w(40).tooltip(label, .{}) else box.px(14);
    if (options.grow) box = box.w(0).grow().minW(0);
    if (options.style == .secondary) box = box.border(tk.outline_variant).borderW(1);
    if (!options.enabled) box = box.opacity(0.45);
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .selected = options.active, .enabled = options.enabled });
    icon(c, kind, 16, fg);
    if (!options.icon_only) ui.text(c, label, .{ .size = sys.size(.body), .weight = .medium, .color = fg, .truncate = .ellipsis });
    box.end();
    const it = c.interact(box.index, .{ .focusable = options.enabled });
    if (!it.clicked or !options.enabled) return false;
    c.changed = true;
    return true;
}

pub fn backButton(c: *ui.Context, sys: System, key_str: []const u8, compact: bool, label: []const u8) bool {
    return iconButton(c, key_str, if (sys.rtl) .chevron_right else .arrow_left, false, sys, if (compact) sys.t("Back") else label);
}

pub fn railButton(
    c: *ui.Context,
    key_str: []const u8,
    kind: ?Icon,
    monogram: ?[]const u8,
    active: bool,
    mention_count: u64,
    dashed_border: bool,
    sys: System,
    help_text: ?[]const u8,
) bool {
    return railPicture(c, key_str, kind, monogram, active, mention_count, dashed_border, sys, help_text, null, null);
}

/// A `railButton` with a picture instead of the monogram, once `avatars` has it.
pub fn railPicture(
    c: *ui.Context,
    key_str: []const u8,
    kind: ?Icon,
    monogram: ?[]const u8,
    active: bool,
    mention_count: u64,
    dashed_border: bool,
    sys: System,
    help_text: ?[]const u8,
    avatars: ?*Avatars,
    url: ?[]const u8,
) bool {
    ui.key(c, key_str);
    const bg = if (active) sys.theme.accent else sys.tokens.surface_low;
    const fg = if (active) sys.theme.accent_text else sys.tokens.on_surface_variant;
    var box = ui.div(c).size(36, 36).rounded(sys.radius).bg(if (active or monogram != null) bg else sys.tokens.surface_lowest.alpha(0)).center().hover(if (active) sys.theme.accent_hover else sys.tokens.surface_high).control();
    if (dashed_border) {
        box = box.border(sys.tokens.outline_variant).borderW(1).dashed();
    } else if (!active and monogram != null) {
        box = box.border(sys.tokens.outline_variant).borderW(1);
    }
    if (help_text) |tip| {
        box = box.tooltip(tip, .{});
        ui.access.describe(c, box.index, .{ .role = .button, .label = tip, .selected = active });
    }
    const it = c.interact(box.index, .{ .focusable = true });
    // The accent stays around the picture of the chosen one.
    const inset: f32 = if (active) 3 else 0;
    if (avatars != null and avatars.?.picture(c, box, url, 36 - 2 * inset, @max(0, sys.radius - inset))) {
        // Nothing else belongs on it.
    } else if (monogram) |txt| {
        ui.text(c, txt, .{ .size = sys.size(.caption), .weight = .bold, .color = if (active) sys.theme.accent_text else sys.theme.text });
    } else if (kind) |k| {
        icon(c, k, 18, fg);
    }
    if (mention_count > 0) {
        const dot_wrap = ui.div(c).absolute().offset(22, -3).px(4).py(1).roundedFull().bg(sys.tokens.mention).center();
        const label = if (mention_count > 9) "9+" else c.print("{d}", .{mention_count});
        ui.text(c, label, .{ .size = sys.size(.caption), .weight = .bold, .color = sys.tokens.on_mention });
        dot_wrap.end();
    }
    box.end();
    if (it.clicked) c.changed = true;
    return it.clicked;
}

/// The mark over the top right corner of an item of the rail that waits for an answer.
pub fn alertMark(c: *ui.Context, sys: System) void {
    const box = ui.div(c).absolute().offset(24, -4).size(16, 16).roundedFull().bg(sys.tokens.error_fill).border(sys.tokens.surface_lowest).borderW(2).center();
    defer box.end();
    ui.text(c, "!", .{ .size = 10, .weight = .bold, .color = sys.tokens.on_error });
}

/// The localpart of a Matrix ID (`@alice:example.org` → `alice`), or the input as-is.
pub fn localpart(user_id: []const u8) []const u8 {
    const start: usize = @intFromBool(user_id.len > 0 and user_id[0] == '@');
    const end = std.mem.findScalar(u8, user_id, ':') orelse user_id.len;
    return if (end > start) user_id[start..end] else user_id;
}

/// What to call a user of a room: the display name, or else the localpart. Never the ID, which only the
/// card of a person shows, unless nothing else tells two people apart.
pub fn personName(c: *ui.Context, members: []const Inbox.RoomMember, user_id: []const u8) []const u8 {
    return personAs(c, members, user_id, Inbox.nameOf(members, user_id));
}

/// Like `personName`, for someone who need not be in the room. A name that a member goes by too has the
/// localpart behind it, or the ID if they share that as well, so nobody passes for another.
// ponytail: folds ASCII case only and reads all members for each name. Only the rows in view ask.
pub fn personAs(c: *ui.Context, members: []const Inbox.RoomMember, user_id: []const u8, display_name: ?[]const u8) []const u8 {
    const name = nameOrLocalpart(display_name, user_id);
    const local = clip(localpart(user_id));
    var is_taken = false;
    for (members) |member| {
        if (std.mem.eql(u8, member.user_id, user_id)) continue;
        if (!std.ascii.eqlIgnoreCase(nameOrLocalpart(member.display_name, member.user_id), name)) continue;
        if (std.ascii.eqlIgnoreCase(clip(localpart(member.user_id)), local)) return c.print("{s} ({s})", .{ name, clip(user_id) });
        is_taken = true;
    }
    return if (is_taken) c.print("{s} ({s})", .{ name, local }) else name;
}

/// A name that looks like an ID, or has nothing to read, is none.
fn nameOrLocalpart(display_name: ?[]const u8, user_id: []const u8) []const u8 {
    const name = clip(std.mem.trim(u8, display_name orelse "", " \t\r\n"));
    return if (name.len == 0 or name[0] == '@') clip(localpart(user_id)) else name;
}

pub const KnownPerson = struct { name: []const u8, avatar_url: ?[]const u8 = null };

/// Someone as the first room that has them shows them, for places that belong to no room.
pub fn knownPerson(c: *ui.Context, rooms: []const Inbox.Room, user_id: []const u8) KnownPerson {
    for (rooms) |room| for (room.members) |member| {
        if (std.mem.eql(u8, member.user_id, user_id)) return .{ .name = personName(c, room.members, user_id), .avatar_url = room.avatars.get(user_id) };
    };
    return .{ .name = clip(localpart(user_id)) };
}

/// Marks a message that mentions the user, by a bar beside it and not by its tint alone. `item` holds
/// the message, and has nothing in it yet.
pub fn mentionMark(c: *ui.Context, sys: System, item: *ui.Div) void {
    item.* = item.bg(sys.tokens.mention.alpha(0.10));
    ui.key(c, "mention-mark");
    // An offset is not turned around from right to left, but a row is.
    const line = ui.div(c).absolute().offset(if (sys.rtl) 8 else -8, 0).wFull().hFull().row();
    const bar = ui.div(c).w(3).hFull().rounded(1.5).bg(sys.tokens.mention);
    ui.access.describe(c, bar.index, .{ .role = .static_text, .label = sys.t("Mentions you") });
    bar.end();
    line.end();
}

/// Tells the chosen row of a list apart by a bar at its start, as its fill alone is too close to that
/// of the others. `row` clips, and has nothing in it yet.
pub fn selectedMark(c: *ui.Context, sys: System) void {
    ui.key(c, "selected-mark");
    // A row, so that it is at the other side from right to left.
    const line = ui.div(c).absolute().offset(0, 0).wFull().hFull().row().py(8);
    ui.div(c).w(3).hFull().rounded(1.5).bg(sys.theme.accent).end();
    line.end();
}

/// The longest Matrix identifier.
const max_text = 255;

/// The first line of untrusted `text`, at most `max_text` bytes.
pub fn clip(text: []const u8) []const u8 {
    return clipTo(text, max_text);
}

pub fn clipTo(text: []const u8, max: usize) []const u8 {
    var end: usize = 0;
    while (end < text.len and end <= max and !std.ascii.isControl(text[end])) end += 1;
    if (end > max) {
        end = max;
        while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    }
    return text[0..end];
}

/// A filter of a list. One of a few values of a setting is `segmented`, and a part of a page `tabButton`.
pub fn listPill(c: *ui.Context, sys: System, label: []const u8, active: bool) bool {
    const tk = sys.tokens;
    ui.key(c, label);
    const bg = if (active) sys.theme.accent else tk.surface_low;
    const box = ui.div(c).h(24).px(9).roundedFull().center().bg(bg).border(if (active) sys.theme.accent else tk.outline_variant).borderW(1).hover(if (active) sys.theme.accent_hover else tk.surface_high).control();
    ui.text(c, label, .{ .size = sys.size(.caption), .weight = .medium, .color = if (active) sys.theme.accent_text else tk.on_surface_variant });
    box.end();
    ui.access.describe(c, box.index, .{ .role = .switch_toggle, .label = label, .selected = active });
    const clicked = c.interact(box.index, .{ .focusable = true }).clicked;
    if (clicked) c.changed = true;
    return clicked;
}

/// Scrolls to what has the keyboard, which NanoUI does not do by itself. For after a layout.
pub fn revealFocus(c: *ui.Context) void {
    if (!c.keyboard_modality) return;
    const index: u32 = for (c.nodes.items, 0..) |node, i| {
        if (node.id == c.focus) break @intCast(i);
    } else return;
    const rect = c.node(index).rect;
    const margin = 8;
    var at = index;
    while (at != 0 and !c.node(at).style.fixed) {
        at = c.node(at).parent;
        const box = c.node(at);
        if (!box.style.scroll) continue;
        const above = box.rect.y + margin - rect.y;
        const below = rect.y + rect.h + margin - box.rect.y - box.rect.h;
        // Of what is higher than the box, the top.
        const by = if (above > 0 or rect.h + 2 * margin > box.rect.h) -above else if (below > 0) below else return;
        ui.setScrollOffset(c, box.id, .y, @max(0, ui.scrollOffset(c, box.id, .y) + by));
        return c.frameIn(0);
    }
}

/// Gives the texts that NanoUI added since the node `from` the size that the user chose.
fn scaleTexts(c: *ui.Context, sys: System, from: u32) void {
    for (c.nodes.items[from..]) |*node| if (node.content == .text) {
        node.content.text.style.size = @round(node.content.text.style.size * sys.font_scale);
    };
}

pub fn checkbox(c: *ui.Context, sys: System, title: []const u8, value: *bool) bool {
    const from: u32 = @intCast(c.nodes.items.len);
    defer scaleTexts(c, sys, from);
    return ui.checkbox(c, title, value);
}

/// A toggle whose label wraps when the window is narrow, instead of running past its card.
pub fn toggle(c: *ui.Context, sys: System, title: []const u8, value: *bool) bool {
    const box: u32 = @intCast(c.nodes.items.len);
    const changed = ui.toggle(c, title, value);
    scaleTexts(c, sys, box);
    c.node(box).style.width = .fill;
    const label_idx = c.node(c.node(box).first_child).next;
    c.node(label_idx).style.grow = 1;
    c.node(label_idx).style.min_width = 0;
    c.node(label_idx).content.text.style.wrap = true;
    return changed;
}

/// NanoUI's choice of one, which the keyboard does not reach by itself.
pub fn segmented(c: *ui.Context, sys: System, options: []const []const u8, selected: *usize) bool {
    const box: u32 = @intCast(c.nodes.items.len);
    var changed = ui.segmented(c, options, selected);
    scaleTexts(c, sys, box);
    c.node(box).style.wrap_rows = 4;
    var part = c.node(box).first_child;
    for (0..options.len) |index| {
        if (c.interact(part, .{ .focusable = true }).clicked and selected.* != index) {
            selected.* = index;
            changed = true;
            c.changed = true;
        }
        part = c.node(part).next;
    }
    return changed;
}

/// A reaction and its count, over whatever is behind it. The own reaction has the stronger border.
/// `emote` is the address of a custom emoji, which stands before `count` once it is loaded.
pub fn reactionPill(c: *ui.Context, sys: System, label: []const u8, emote: ?[]const u8, count: []const u8, own: bool, enabled: bool) bool {
    const box = ui.div(c).row().h(space.target_min).px(8).center().roundedFull().border(if (own) sys.tokens.outline else sys.tokens.outline_variant).borderW(1).opacity(if (enabled) 1 else 0.6);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .enabled = enabled, .selected = own });
    const drawn = if (emote) |url| if (sys.pictures) |pictures| drawn: {
        const rect = c.rects.get(c.node(box.index).id);
        if (rect == null) c.frameIn(0);
        const seen = if (rect) |r| r.y < c.size.h and r.y + r.h > 0 else false;
        _ = box.gap(4).tooltip(label, .{});
        break :drawn pictures.emote(c, url, 32, 16, seen);
    } else false else false;
    ui.text(c, if (drawn) count else label, .{ .size = sys.size(.label), .weight = if (own) .semibold else .medium, .color = if (own) sys.theme.text else sys.tokens.on_surface_variant });
    if (!enabled) return false;
    _ = box.hover(sys.tokens.surface_high).control();
    const clicked = c.interact(box.index, .{ .focusable = true }).clicked;
    if (clicked) c.changed = true;
    return clicked;
}

/// The small heading over a part of a panel.
pub fn sectionTitle(c: *ui.Context, sys: System, title: []const u8) void {
    ui.text(c, title, .{ .size = sys.size(.caption), .weight = .bold, .color = sys.tokens.on_surface_variant });
}

pub fn sectionCard(c: *ui.Context, sys: System) ui.Div {
    return ui.div(c).column().wFull().p(space.lg).gap(space.sm).rounded(sys.radius).bg(sys.tokens.surface_low).border(sys.tokens.outline_variant).borderW(1);
}

/// Centered empty state with explicitly centered wrapped text (NanoUI gives wrapped text `fill` width).
pub fn emptyState(c: *ui.Context, sys: System, icon_kind: ?Icon, icon_color: ?Color, heading: ?[]const u8, detail: ?[]const u8) void {
    const tk = sys.tokens;
    const box = ui.div(c).column().wFull().maxW(360).itemsCenter().gap(8);
    defer box.end();
    if (icon_kind) |k| icon(c, k, 22, icon_color orelse tk.on_surface_variant);
    if (heading) |h| ui.text(c, h, .{ .size = sys.size(.message), .weight = .semibold, .color = sys.theme.text, .wrap = true, .text_align = .center });
    if (detail) |d| ui.text(c, d, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
}

/// The next preset, instead of the colors of the user too.
/// Mono while the system is dark and Paper while it is light. Colors that the user chose end it.
pub fn followSystem(is_dark: bool, preset: *usize, custom: *ThemeCustomization) void {
    if (!custom.follow_system_theme) return;
    if (custom.palette != null) custom.follow_system_theme = false else preset.* = if (is_dark) 0 else 1;
}

pub fn cycleTheme(c: *ui.Context, preset: *usize, custom: *ThemeCustomization) void {
    if (custom.palette == null) preset.* = (preset.* + 1) % presets.len;
    custom.palette = null;
    custom.follow_system_theme = false;
    c.changed = true;
}

pub fn skeletonRoomRow(c: *ui.Context, key_str: []const u8, sys: System, alpha: f32) void {
    ui.key(c, key_str);
    const tk = sys.tokens;
    const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface.alpha(alpha)).border(tk.outline_variant.alpha(alpha)).borderW(1);
    defer card.end();
    ui.div(c).size(30, 30).rounded(sys.radius).bg(tk.surface_high.alpha(alpha)).end();
    const lines = ui.div(c).column().grow().gap(6);
    defer lines.end();
    ui.div(c).w(108).h(10).rounded(sys.radius_sm).bg(tk.surface_high.alpha(alpha)).end();
    ui.div(c).w(148).h(8).rounded(sys.radius_sm).bg(tk.surface_highest.alpha(alpha)).end();
}

/// How a row of the room list draws a room.
pub const RoomRow = struct {
    initial: []const u8,
    /// The picture of the room instead of the initial, once `avatars` has it.
    avatars: ?*Avatars,
    url: ?[]const u8,
    title: []const u8,
    subtitle: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,
    unread: u64 = 0,
    highlight: u64 = 0,
    encrypted: bool = false,
    selected: bool = false,
    /// The user marked it as unread. A count says more, so the dot is only for a room without one.
    marked: bool = false,
    /// It never notifies.
    muted: bool = false,
    /// Of the other person in a direct chat.
    presence: ?Presence.State = null,
    /// Who is in the call of the room. Null for a room without one.
    call: ?RtcRoomBadge.RtcSummary = null,
    /// One line, with a small picture and without the subtitle.
    compact: bool = false,
};

/// How many messages are new, with a sign for mentions, so that they never rely on color alone.
pub fn countBadge(c: *ui.Context, sys: System, unread: u64, highlight: u64) void {
    const tk = sys.tokens;
    if (highlight > 0) {
        const count = @max(unread, highlight);
        badge(c, sys, if (count > 99) "@ 99+" else c.print("@ {d}", .{count}), tk.mention, tk.on_mention, null);
    } else if (unread > 0) {
        badge(c, sys, if (unread > 99) "99+" else c.print("{d}", .{unread}), sys.theme.accent, sys.theme.accent_text, null);
    }
}

/// The heights of `roomRow`, for a list that does not build all of its rows. Both change together.
pub const RoomRowSizes = struct {
    compact: bool,
    title: f32,
    bold_title: f32,
    small: f32,
    badge: f32,

    pub fn of(c: *ui.Context, sys: System, compact: bool) RoomRowSizes {
        return .{
            .compact = compact,
            .title = lineHeight(c, sys, .body, .medium),
            .bold_title = lineHeight(c, sys, .body, .semibold),
            .small = lineHeight(c, sys, .caption, .regular),
            .badge = badgeHeight(c, sys),
        };
    }

    pub fn height(self: RoomRowSizes, it: RoomRow) f32 {
        const has_count = it.unread > 0 or it.highlight > 0;
        const below = !self.compact and it.subtitle != null;
        var top = if (has_count or it.marked or it.selected) self.bold_title else self.title;
        if (it.call) |summary| if ((summary.participant_count orelse 0) > 0) {
            top = @max(top, self.badge);
        };
        if (!self.compact and it.timestamp != null) top = @max(top, self.small);
        const count: f32 = if (has_count) self.badge else 0;
        const meta = if (below) top + 2 + @max(self.small, count) else @max(top, count);
        return @max(@as(f32, if (self.compact) 24 else 32), meta);
    }
};

/// The height of one line of text, which does not depend on its letters.
pub fn lineHeight(c: *ui.Context, sys: System, role: TextRole, weight: ui.Weight) f32 {
    return ui.measureText(c, "", .{ .size = sys.size(role), .weight = weight }, null).h;
}

pub fn badgeHeight(c: *ui.Context, sys: System) f32 {
    return lineHeight(c, sys, .caption, .semibold) + 4;
}

pub fn roomRow(c: *ui.Context, sys: System, room_row: RoomRow) void {
    const tk = sys.tokens;
    const it = room_row;
    const side: f32 = if (it.compact) 24 else 32;
    const row = ui.div(c).row().wFull().itemsCenter().gap(if (it.compact) 8 else 10);
    defer row.end();
    {
        const avatar = ui.div(c).size(side, side).rounded(@min(sys.radius, side / 3)).bg(if (it.selected) tk.surface_highest else tk.surface_high).border(tk.outline_variant).borderW(1).center();
        defer avatar.end();
        if (it.avatars == null or !it.avatars.?.picture(c, avatar, it.url, side, @min(sys.radius, side / 3))) ui.text(c, it.initial, .{ .size = if (it.compact) 10 else 12, .weight = .bold, .color = sys.theme.text });
        if (it.presence) |state| Presence.mark(c, sys, state, side);
    }
    const meta = ui.div(c).column().grow().minW(0).gap(2);
    defer meta.end();
    const has_count = it.unread > 0 or it.highlight > 0;
    const below = !it.compact and it.subtitle != null;
    {
        const top = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer top.end();
        if (it.call) |summary| RtcRoomBadge.icon(c, .call_room, 13, if (summary.joined_locally) toneColors(sys, .success).fg else tk.on_surface_variant);
        ui.text(c, it.title, .{
            .size = sys.size(.body),
            .weight = if (has_count or it.marked or it.selected) .semibold else .medium,
            .color = sys.theme.text,
            .truncate = .ellipsis,
        });
        ui.spacer(c);
        if (it.call) |summary| RtcRoomBadge.pill(c, sys, summary);
        if (it.timestamp) |ts| if (!it.compact) ui.text(c, ts, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        if (it.muted) icon(c, .bell_off, 12, tk.on_surface_variant);
        if (it.marked and !has_count) unreadDot(c, sys);
        if (!below) countBadge(c, sys, it.unread, it.highlight);
    }
    if (below) {
        const bottom = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer bottom.end();
        ui.text(c, it.subtitle.?, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.spacer(c);
        countBadge(c, sys, it.unread, it.highlight);
    }
}
