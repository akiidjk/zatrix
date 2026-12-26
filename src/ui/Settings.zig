const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const EncryptionSetup = @import("EncryptionSetup.zig");
const Profile = @import("Profile.zig");
const Avatars = @import("Avatars.zig");
const Dialog = @import("Dialog.zig");
const PushRules = @import("../client/PushRules.zig");
const Palette = design.Palette;
const Settings = @This();

pub const Tab = enum(usize) {
    appearance = 0,
    account = 1,
    notifications = 2,
    accessibility = 3,
    shortcuts = 4,
    privacy = 5,
    chat = 6,

    fn label(self: Tab) []const u8 {
        return switch (self) {
            .appearance => "Appearance",
            .account => "Account and encryption",
            .notifications => "Notifications",
            .accessibility => "Accessibility",
            .shortcuts => "Keyboard shortcuts",
            .privacy => "Privacy",
            .chat => "Chat",
        };
    }

    fn shortLabel(self: Tab) []const u8 {
        return switch (self) {
            .appearance => "Appearance",
            .account => "Account",
            .notifications => "Notifications",
            .accessibility => "Accessibility",
            .shortcuts => "Shortcuts",
            .privacy => "Privacy",
            .chat => "Chat",
        };
    }

    fn iconKind(self: Tab) design.Icon {
        return switch (self) {
            .appearance => .palette,
            .account => .shield,
            .notifications => .bell,
            .accessibility => .contrast,
            .shortcuts => .keyboard,
            .privacy => .eye_off,
            .chat => .forum,
        };
    }
};

pub const E2EEState = struct {
    status: Inbox.Crypto.Status = .disabled,
    verifications: []const Inbox.Crypto.Verification = &.{},
    /// Set for a signed-in session.
    setup: ?*EncryptionSetup = null,
    worker: ?*Inbox.Worker = null,
    /// Set for a signed-in session, like `avatars`.
    profile: ?*Profile = null,
    avatars: ?*Avatars = null,
    notice: ?[]const u8 = null,
    notice_failed: bool = false,
    rooms: []const Inbox.Room = &.{},
    /// Those of the user, once they are read.
    devices: ?[]const Device = null,
    device_id: []const u8 = "",
};

pub const Device = @import("../Workspace.zig").InspectedDevices.DeviceEntry;

pub const Action = union(enum) {
    none,
    close,
    sign_out,
    open_connection,
    retry_crypto,
    verification_step: struct {
        user_id: []const u8,
        flow_id: []const u8,
        step: Inbox.Crypto.VerificationAction,
    },
    refresh_devices,
    verify_device: []const u8,
    trust_device: struct { device_id: []const u8, trust: Inbox.Crypto.LocalTrust },
    set_room_notifications: struct {
        room_id: []const u8,
        mode: PushRules.Mode,
    },
};

is_open: bool = false,
tab: Tab = .appearance,
desktop_notifications: bool = true,
notification_sounds: bool = true,
notification_mode: usize = 0,
/// Set by the workspace from the notification adapter.
system_notifications: enum { available, unavailable, failing } = .unavailable,
send_read_receipts: bool = true,
show_typing: bool = true,
show_link_previews: bool = true,
encrypted_link_previews: bool = false,
themes: Palette.Saved = .{},
/// What is open over the themes.
theme_form: enum { none, save, import } = .none,
theme_input: ui.TextBuffer = .{},
theme_notice: []const u8 = "",
/// The color that is being changed, and its hex digits.
part: ?Palette.Part = null,
hex_input: ui.TextBuffer = .{},
/// The color that it stands for. Another one came from elsewhere, like the next theme.
hex_color: u24 = 0,
saved_notice: bool = false,
/// The choices could not be written to disk.
save_failed: bool = false,

const all_tabs = [_]Tab{ .appearance, .chat, .account, .notifications, .accessibility, .shortcuts, .privacy };

/// What outlives the session and the program.
pub const Choices = struct {
    desktop_notifications: bool = true,
    notification_sounds: bool = true,
    notification_mode: usize = 0,
    send_read_receipts: bool = true,
    show_typing: bool = true,
    show_link_previews: bool = true,
    encrypted_link_previews: bool = false,
    themes: Palette.Saved = .{},
};

pub fn deinit(self: *Settings) void {
    self.theme_input.deinit();
    self.hex_input.deinit();
}

pub fn choices(self: *const Settings) Choices {
    var now: Choices = .{};
    inline for (comptime std.meta.fieldNames(Choices)) |name| @field(now, name) = @field(self, name);
    return now;
}

pub fn choose(self: *Settings, next: Choices) void {
    inline for (comptime std.meta.fieldNames(Choices)) |name| @field(self, name) = @field(next, name);
}

pub fn view(
    self: *Settings,
    c: *ui.Context,
    sys: design.System,
    preset: *usize,
    custom: *design.ThemeCustomization,
    user_id: []const u8,
    is_preview: bool,
    e2ee: E2EEState,
) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    // What is open over the themes goes first.
    if (self.theme_form != .none and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        self.theme_form = .none;
        c.changed = true;
    }
    var dialog = Dialog.begin(c, sys, .{ .key = "settings", .title = c.print("Settings / {s}", .{self.tab.label()}), .size = .wide, .scroll = false });
    defer dialog.end();

    if (compact) {
        const tabs_bar = ui.div(c).row().wFull().px(10).py(8).gap(6).wrapRows(6).bg(tk.surface_low);
        for (all_tabs) |t| {
            if (design.filterPill(c, c.print("stab-m:{s}", .{@tagName(t)}), t.shortLabel(), self.tab == t, sys)) {
                self.tab = t;
                self.saved_notice = false;
            }
        }
        tabs_bar.end();
        design.hLine(c, tk.outline_variant);
    }

    // Above what scrolls, so that it is in view on a long tab.
    if (e2ee.notice) |msg| {
        ui.key(c, "set-notice");
        const bar = ui.div(c).wFull().px(if (compact) 14 else 24).py(8).bg(tk.surface_low);
        ui.text(c, msg, .{ .size = 12, .color = if (e2ee.notice_failed) tk.warning else tk.info, .wrap = true });
        bar.end();
        design.hLine(c, tk.outline_variant);
    }

    // The key keeps the scroll position when the notice comes and goes.
    ui.key(c, "set-body");
    const body = ui.div(c).row().wFull().grow().bg(sys.theme.background);

    if (!compact) {
        const nav = ui.div(c).column().w(230).hFull().scrollY().bg(tk.surface_low).p(10).gap(4);
        for (all_tabs) |t| {
            ui.key(c, c.print("stab:{s}", .{@tagName(t)}));
            const active = self.tab == t;
            var item = ui.div(c).row().wFull().px(10).py(8).gap(9).itemsCenter().rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).hover(tk.surface_high).control();
            if (active) item = item.border(tk.outline_variant).borderW(1);
            design.icon(c, t.iconKind(), 15, if (active) sys.theme.text else tk.on_surface_variant);
            ui.text(c, t.shortLabel(), .{ .size = 13, .weight = if (active) .semibold else .medium, .color = if (active) sys.theme.text else tk.on_surface_variant });
            item.end();
            ui.access.describe(c, item.index, .{ .role = .tab, .label = t.shortLabel(), .selected = active });
            if (c.interact(item.index, .{ .focusable = true }).clicked) {
                self.tab = t;
                self.saved_notice = false;
                c.changed = true;
            }
        }
        ui.spacer(c);
        design.hLine(c, tk.outline_variant);
        {
            const blocked = if (e2ee.setup) |setup| setup.blocksSignOut() else false;
            const out_label: []const u8 = if (is_preview) "Exit preview" else "Sign out";
            ui.key(c, "stab-signout");
            var item = ui.div(c).row().wFull().px(10).py(8).gap(9).itemsCenter().rounded(sys.radius).opacity(if (blocked) 0.45 else 1);
            if (blocked) {
                item = item.tooltip("Wait until the key backup is set up.", .{});
            } else {
                item = item.hover(tk.error_container).control();
            }
            ui.access.describe(c, item.index, .{ .role = .button, .label = out_label, .enabled = !blocked });
            const hit = if (!blocked) c.interact(item.index, .{ .focusable = true }) else null;
            design.icon(c, .log_out, 15, tk.@"error");
            ui.text(c, out_label, .{ .size = 13, .weight = .medium, .color = tk.@"error" });
            item.end();
            if (blocked) ui.text(c, "Wait until the key backup is set up.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
            if (hit) |h| if (h.clicked) {
                action = .sign_out;
                c.changed = true;
            };
        }
        design.hLine(c, tk.outline_variant);
        const foot = ui.div(c).column().wFull().pt(8).gap(2);
        ui.text(c, user_id, .{ .size = 12, .weight = .medium, .truncate = .ellipsis });
        const unverified = count: {
            var n: usize = 0;
            for (e2ee.devices orelse &.{}) |device| n += @intFromBool(!device.isTrusted());
            break :count n;
        };
        ui.text(c, if (is_preview) "Preview session" else if (e2ee.devices) |devices| c.print("{d} {s}{s}", .{
            devices.len,
            if (devices.len == 1) "device" else "devices",
            if (unverified > 0) c.print(" · {d} unverified", .{unverified}) else "",
        }) else "Active session", .{ .size = 11, .color = tk.on_surface_variant });
        foot.end();
        nav.end();
        design.vLine(c, tk.outline_variant);
    }

    // Active settings panel
    const scroll = ui.div(c).column().grow().hFull().scrollY().p(if (compact) 14 else 24).gap(20);
    const inner = ui.div(c).column().wFull().maxW(760).gap(20);

    switch (self.tab) {
        .appearance => self.viewAppearance(c, sys, preset, custom, compact),
        .account => {
            action = self.viewAccount(c, sys, user_id, is_preview, e2ee, action);
        },
        .notifications => {
            action = self.viewNotifications(c, sys, e2ee.rooms, action);
        },
        .accessibility => self.viewAccessibility(c, sys, custom),
        .shortcuts => self.viewShortcuts(c, sys),
        .privacy => self.viewPrivacy(c, sys),
        .chat => viewChat(c, sys, &custom.chat, compact),
    }
    inner.end();
    scroll.end();
    body.end();

    dialog.footer(c, sys);
    if (ui.button(c, "Reset defaults", .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) {
        preset.* = 0;
        custom.reset();
        // Not what others may see of the user, which nobody expects to change here.
        self.choose(.{ .send_read_receipts = self.send_read_receipts, .show_typing = self.show_typing, .themes = self.themes });
        self.part = null;
        self.saved_notice = false;
        c.changed = true;
    }
    ui.spacer(c);
    if (self.save_failed) {
        design.statusChip(c, sys, "Not saved on this device", .warning);
    } else if (self.saved_notice) {
        design.statusChip(c, sys, "Saved", .success);
    }
    if (ui.button(c, "Done", .{ .variant = .primary, .size = 13, .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed and action == .none) action = .close;
    return action;
}

fn viewAppearance(self: *Settings, c: *ui.Context, sys: design.System, preset: *usize, custom: *design.ThemeCustomization, compact: bool) void {
    const tk = sys.tokens;

    self.viewThemes(c, sys, preset, custom, compact);

    design.hLine(c, tk.outline_variant);

    // The colors, and beside them what they do.
    {
        const both = if (compact) ui.div(c).column().wFull().gap(16) else ui.div(c).row().wFull().gap(16);
        defer both.end();
        self.viewColors(c, sys, preset.*, custom);
        viewSample(c, sys, custom);
    }

    design.hLine(c, tk.outline_variant);

    // Accent override swatches
    {
        const sec = ui.div(c).column().wFull().gap(8);
        ui.text(c, "Accent color", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const row = ui.div(c).row().wFull().gap(8).wrapRows(6);
        for (design.accent_swatches, 0..) |sw, idx| {
            ui.key(c, c.print("accent:{d}", .{idx}));
            const own = Palette.toHex(sw.color orelse design.presets[preset.*].theme.accent);
            const accent = @backingInt(Palette.Part.accent);
            const active = if (custom.palette) |palette| palette.colors[accent] == own else custom.accent_swatch == idx;
            const chip = ui.div(c).row().px(10).py(6).gap(6).itemsCenter().rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).border(if (active) sys.theme.accent else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
            const dot_color = sw.color orelse design.presets[preset.*].theme.accent;
            ui.div(c).size(12, 12).roundedFull().bg(dot_color).border(tk.outline_variant).borderW(1).end();
            ui.text(c, sw.name, .{ .size = 12, .weight = if (active) .semibold else .medium });
            chip.end();
            if (chip.clicked()) {
                if (custom.palette) |*palette| {
                    palette.colors[accent] = own;
                    self.part = null;
                } else {
                    custom.accent_swatch = idx;
                    self.part = null;
                }
                self.saved_notice = true;
                c.changed = true;
            }
        }
        row.end();
        sec.end();
    }

    design.hLine(c, tk.outline_variant);

    // Typography, density & radius
    {
        const grid = if (compact) ui.div(c).column().wFull().gap(10) else ui.div(c).row().wFull().gap(12);
        {
            const card = design.sectionCard(c, sys);
            ui.text(c, "Spacing", .{ .size = 13, .weight = .semibold });
            var dens = custom.density.index();
            if (ui.segmented(c, &.{ "Compact", "Default", "Spacious" }, &dens)) {
                custom.density = design.Density.fromIndex(dens);
                self.saved_notice = true;
                c.changed = true;
            }
            card.end();
        }
        {
            const card = design.sectionCard(c, sys);
            ui.text(c, "Corner radius", .{ .size = 13, .weight = .semibold });
            var rad = custom.radius_mode.index();
            if (ui.segmented(c, &.{ "Sharp", "Default", "Soft" }, &rad)) {
                custom.radius_mode = design.RadiusMode.fromIndex(rad);
                self.saved_notice = true;
                c.changed = true;
            }
            card.end();
        }
        grid.end();
    }

    // Font scale slider
    {
        const card = design.sectionCard(c, sys);
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, "Text size", .{ .size = 13, .weight = .semibold });
        ui.text(c, c.print("{d}px", .{@as(i32, @intFromFloat(@round(13.0 * custom.font_scale)))}), .{ .size = 12, .color = tk.on_surface_variant });
        top.end();
        if (ui.slider(c, &custom.font_scale, .{ .min = 0.85, .max = 1.25, .width = .fill })) {
            self.saved_notice = true;
            c.changed = true;
        }
        card.end();
    }
}

/// The presets, and the themes that the user saved.
fn viewThemes(self: *Settings, c: *ui.Context, sys: design.System, preset: *usize, custom: *design.ThemeCustomization, compact: bool) void {
    const tk = sys.tokens;
    const sec = ui.div(c).column().wFull().gap(10);
    defer sec.end();
    {
        const hdr = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(6);
        defer hdr.end();
        ui.text(c, "Theme", .{ .size = sys.scaleFont(16), .weight = .semibold });
        if (custom.isCustom()) design.statusChip(c, sys, "Custom", .info);
        ui.spacer(c);
        if (ui.button(c, "Save theme", .{ .variant = .secondary, .size = 12, .focusable = true }).clicked) self.openForm(.save);
        if (ui.button(c, "Import theme", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) self.openForm(.import);
    }
    ui.text(c, "Mono and Cobalt are dark, Paper is light.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });

    if (self.theme_form != .none) self.viewThemeForm(c, preset.*, custom);
    if (self.theme_notice.len > 0) ui.text(c, self.theme_notice, .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });

    const grid = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().gap(10);
    const descs = [_][]const u8{ "Dark gray", "Warm and light", "Dark blue" };
    for (design.presets, 0..) |p, idx| {
        ui.key(c, c.print("preset:{d}", .{idx}));
        const selected = custom.palette == null and preset.* == idx;
        const card = ui.div(c).column().grow().p(12).gap(6).rounded(sys.radius).bg(if (selected) tk.surface_high else tk.surface_low).border(if (selected) sys.theme.accent else tk.outline_variant).borderW(if (selected) 2 else 1).hover(tk.surface_high).control();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, p.name, .{ .size = 13, .weight = .semibold, .color = sys.theme.text });
        dots(c, p.palette());
        top.end();
        ui.text(c, descs[idx], .{ .size = 11, .color = tk.on_surface_variant });
        card.end();
        ui.access.describe(c, card.index, .{ .role = .button, .label = p.name, .selected = selected });
        if (c.interact(card.index, .{ .focusable = true }).clicked) {
            preset.* = idx;
            custom.palette = null;
            self.part = null;
            self.saved_notice = true;
            c.changed = true;
        }
    }
    grid.end();

    if (self.themes.len == 0) return;
    ui.text(c, "Saved themes", .{ .size = sys.scaleFont(13), .weight = .semibold });
    const list = ui.div(c).row().wFull().gap(8).wrapRows(8);
    defer list.end();
    var gone: ?usize = null;
    for (self.themes.slice(), 0..) |*theme, idx| {
        ui.key(c, c.print("theme:{s}", .{theme.title()}));
        const selected = std.meta.eql(custom.palette, theme.palette);
        const chip = ui.div(c).row().px(6).py(4).gap(4).itemsCenter().rounded(sys.radius).bg(if (selected) tk.surface_high else tk.surface_low).border(if (selected) sys.theme.accent else tk.outline_variant).borderW(1);
        defer chip.end();
        const name = c.print("{s}", .{theme.title()});
        const pick = ui.div(c).row().px(4).py(3).gap(8).itemsCenter().rounded(design.radii.sm).hover(tk.surface_high).control();
        dots(c, theme.palette);
        const title = ui.div(c).maxW(200);
        ui.text(c, name, .{ .size = 12, .weight = if (selected) .semibold else .medium, .truncate = .ellipsis });
        title.end();
        pick.end();
        ui.access.describe(c, pick.index, .{ .role = .button, .label = name, .selected = selected });
        if (c.interact(pick.index, .{ .focusable = true }).clicked) {
            custom.palette = theme.palette;
            custom.accent_swatch = 0;
            self.part = null;
            self.saved_notice = true;
            c.changed = true;
        }
        if (design.iconButton(c, "theme-share", .copy, false, sys, c.print("Copy {s} to share it", .{name}))) {
            c.clipboard.write(c.clipboard.ctx, c.print("{f}", .{theme.*}));
            self.theme_notice = "Copied. Others can paste it under Import theme.";
            c.changed = true;
        }
        if (design.iconButton(c, "theme-delete", .close, false, sys, c.print("Delete {s}", .{name}))) gone = idx;
    }
    if (gone) |idx| {
        self.themes.remove(idx);
        c.changed = true;
    }
}

fn dots(c: *ui.Context, palette: Palette) void {
    const row = ui.div(c).row().gap(3);
    defer row.end();
    for ([_]Palette.Part{ .background, .card, .accent }) |part| {
        ui.div(c).size(12, 12).roundedFull().bg(palette.get(part)).border(palette.get(.muted)).borderW(1).end();
    }
}

fn openForm(self: *Settings, form: @FieldType(Settings, "theme_form")) void {
    self.theme_form = if (self.theme_form == form) .none else form;
    self.theme_input.set("");
    self.theme_notice = "";
}

fn viewThemeForm(self: *Settings, c: *ui.Context, preset: usize, custom: *design.ThemeCustomization) void {
    const saves = self.theme_form == .save;
    ui.key(c, c.print("theme-form:{t}", .{self.theme_form}));
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    const entered = ui.textField(c, &self.theme_input, .{ .placeholder = if (saves) "Name of the theme" else "Paste a theme: Name #0B100E …", .width = .fill, .size = 12 }).submitted;
    const clicked = ui.button(c, if (saves) "Save" else "Import", .{ .variant = .primary, .size = 12, .focusable = true }).clicked;
    if (ui.button(c, "Cancel", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) return self.openForm(.none);
    if (!entered and !clicked) return;
    c.changed = true;
    const theme = if (saves) Palette.Named.init(self.theme_input.text(), paletteOf(preset, custom.*)) else Palette.Named.parse(self.theme_input.text());
    if (theme) |t| if (self.themes.put(t)) {
        custom.palette = t.palette;
        custom.accent_swatch = 0;
        self.part = null;
        self.openForm(.none);
        self.saved_notice = true;
        return;
    };
    self.theme_notice = if (theme != null) "There is no room for more themes. Delete one first." else if (saves) "Enter a name of up to 40 letters, without #." else "This is not a theme. It has a name and seven colors.";
}

/// The colors in use, without what high contrast makes of them.
fn paletteOf(preset: usize, custom: design.ThemeCustomization) Palette {
    return custom.palette orelse design.presets[preset].withCustomization(.{ .accent_swatch = custom.accent_swatch }).palette();
}

fn viewColors(self: *Settings, c: *ui.Context, sys: design.System, preset: usize, custom: *design.ThemeCustomization) void {
    const tk = sys.tokens;
    const col = ui.div(c).column().wFull().gap(6);
    defer col.end();
    ui.text(c, "Colors", .{ .size = sys.scaleFont(14), .weight = .semibold });
    var palette = paletteOf(preset, custom.*);
    const before = palette;
    for (std.enums.values(Palette.Part)) |part| {
        const color = &palette.colors[@backingInt(part)];
        const is_open = self.part == part;
        ui.key(c, c.print("color:{t}", .{part}));
        const box = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(if (is_open) sys.theme.accent else tk.outline_variant).borderW(1);
        defer box.end();
        const row = ui.div(c).row().wFull().px(10).py(7).gap(8).itemsCenter().rounded(sys.radius).hover(tk.surface_high).control();
        ui.text(c, part.label(), .{ .size = 12, .weight = .medium });
        ui.spacer(c);
        const digits = c.print("#{X:0>6}", .{color.*});
        ui.text(c, digits, .{ .size = 12, .color = tk.on_surface_variant });
        ui.div(c).size(18, 18).rounded(design.radii.sm).bg(.hex(color.*)).border(tk.outline).borderW(1).end();
        row.end();
        ui.access.describe(c, row.index, .{ .role = .button, .label = c.print("{s}, {s}", .{ part.label(), digits }), .selected = is_open });
        if (c.interact(row.index, .{ .focusable = true }).clicked) {
            self.part = if (is_open) null else part;
            self.hex_input.set(digits);
            c.changed = true;
        }
        if (!is_open) continue;
        const edit = ui.div(c).column().wFull().px(10).pt(6).pb(10).gap(4);
        defer edit.end();
        if (color.* != self.hex_color) self.hex_input.set(digits);
        defer self.hex_color = color.*;
        _ = ui.textField(c, &self.hex_input, .{ .label = c.print("{s} as hex", .{part.label()}), .placeholder = "#0B100E", .width = .fill, .size = 12 });
        if (Palette.parseColor(self.hex_input.text())) |value| color.* = value else ui.text(c, "Six hex digits, like #0B100E.", .{ .size = 11, .color = tk.warning });
        for ([_]struct { []const u8, u5 }{ .{ "Red", 16 }, .{ "Green", 8 }, .{ "Blue", 0 } }) |channel| {
            const line = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer line.end();
            const name = ui.div(c).w(44);
            ui.text(c, channel[0], .{ .size = 11, .color = tk.on_surface_variant });
            name.end();
            var value: f32 = @floatFromInt(color.* >> channel[1] & 0xff);
            if (ui.slider(c, &value, .{ .min = 0, .max = 255, .width = .fill })) {
                color.* = color.* & ~(@as(u24, 0xff) << channel[1]) | @as(u24, @intFromFloat(@round(value))) << channel[1];
                self.hex_input.set(c.print("#{X:0>6}", .{color.*}));
            }
        }
    }
    if (!palette.isReadable()) ui.text(c, "Some text will be hard to read with these colors.", .{ .size = 12, .color = tk.warning, .wrap = true });
    if (std.meta.eql(palette, before)) return;
    custom.palette = palette;
    custom.accent_swatch = 0;
    self.saved_notice = true;
    c.changed = true;
}

fn viewSample(c: *ui.Context, sys: design.System, custom: *const design.ThemeCustomization) void {
    const tk = sys.tokens;
    {
        const wrap = ui.div(c).column().wFull().gap(6);
        ui.text(c, "Live preview", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
        const preview = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
        const ph = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(6).bg(tk.surface_lowest);
        design.icon(c, .tag, 13, tk.on_surface_variant);
        ui.text(c, "general", .{ .size = 12, .weight = .semibold });
        ui.spacer(c);
        ui.text(c, "14 online", .{ .size = 11, .color = tk.on_surface_variant });
        ph.end();
        design.hLine(c, tk.outline_variant);
        const pm = ui.div(c).column().wFull().p(12).gap(custom.density.messageGap()).bg(sys.theme.background);
        previewMsg(c, sys, "M", "Morgan", "14:08", "The timeline keeps its place now.");
        {
            const div = ui.div(c).row().wFull().itemsCenter().gap(8);
            ui.div(c).grow().h(1).bg(tk.mention).end();
            ui.text(c, "NEW", .{ .size = 10, .weight = .semibold, .color = tk.mention });
            ui.div(c).grow().h(1).bg(tk.mention).end();
            div.end();
        }
        previewMsg(c, sys, "A", "Alex", "14:21", "I will try Paper in daylight.");
        pm.end();
        design.hLine(c, tk.outline_variant);
        {
            const pc = ui.div(c).row().wFull().px(12).py(8).itemsCenter().justifyBetween().gap(8).bg(tk.surface);
            ui.text(c, "Message #general…", .{ .size = 12, .color = tk.on_surface_variant, .truncate = .ellipsis });
            design.badge(c, "Send", sys.theme.accent, sys.theme.accent_text, null);
            pc.end();
        }
        preview.end();
        wrap.end();
    }
}

fn previewMsg(c: *ui.Context, sys: design.System, initials: []const u8, author: []const u8, ts: []const u8, body: []const u8) void {
    const tk = sys.tokens;
    const row = ui.div(c).row().wFull().gap(10);
    const av = ui.div(c).size(26, 26).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
    ui.text(c, initials, .{ .size = 10, .weight = .bold });
    av.end();
    const col = ui.div(c).column().grow().gap(2);
    const meta = ui.div(c).row().gap(6).itemsCenter();
    ui.text(c, author, .{ .size = sys.scaleFont(12), .weight = .semibold });
    ui.text(c, ts, .{ .size = 11, .color = tk.on_surface_variant });
    meta.end();
    ui.text(c, body, .{ .size = sys.scaleFont(13), .wrap = true });
    col.end();
    row.end();
}

fn viewAccount(
    _: *Settings,
    c: *ui.Context,
    sys: design.System,
    user_id: []const u8,
    is_preview: bool,
    e2ee: E2EEState,
    existing: Action,
) Action {
    const tk = sys.tokens;
    var action = existing;

    const card = design.sectionCard(c, sys);
    if (e2ee.profile) |profile| {
        profile.view(c, sys, e2ee.worker.?, e2ee.avatars.?, user_id);
    } else {
        const row = ui.div(c).row().wFull().itemsCenter().gap(14);
        const av = ui.div(c).size(48, 48).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        design.icon(c, .users, 20, sys.theme.text);
        av.end();
        const info = ui.div(c).column().grow().gap(3);
        ui.text(c, user_id, .{ .size = sys.scaleFont(15), .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, if (is_preview) "Offline UI preview account" else "Signed-in Matrix account", .{ .size = 12, .color = tk.on_surface_variant });
        info.end();
        row.end();
    }
    card.end();

    // E2EE & device verification
    const sec_card = design.sectionCard(c, sys);
    const sec_hdr = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
    ui.text(c, "Encryption", .{ .size = sys.scaleFont(14), .weight = .semibold });
    const chip: struct { []const u8, design.Tone } = if (is_preview)
        .{ "Preview", .neutral }
    else switch (e2ee.status) {
        .ready => .{ "Ready", .success },
        .closed => .{ "Opening", .info },
        .locked => .{ "Keyring locked", .warning },
        .failed => .{ "Cannot be opened", .danger },
        .disabled => .{ "Not in this build", .warning },
    };
    design.statusChip(c, sys, chip[0], chip[1]);
    sec_hdr.end();

    if (is_preview) {
        ui.text(c, "Sign in to verify devices and recover encrypted messages.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    } else if (e2ee.status == .disabled) {
        ui.text(c, "This build has no encryption. Build with -Dcrypto=true to use encrypted rooms, device verification and key backup.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    } else if (e2ee.status == .locked or e2ee.status == .failed) {
        ui.text(c, "Unlock the system keyring and try again to open the keys of this device.", .{ .size = 12, .color = tk.warning, .wrap = true });
        if (ui.button(c, "Retry unlock", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) {
            action = .retry_crypto;
        }
    } else if (e2ee.status == .ready) {
        if (e2ee.setup) |setup| setup.view(c, sys, e2ee.worker.?, user_id);

        // Running verifications
        for (e2ee.verifications, 0..) |v, idx| {
            design.hLine(c, tk.outline_variant);
            ui.key(c, c.print("ver:{d}", .{idx}));
            const is_match_step = v.phase == .keys_exchanged;
            const vbox = ui.div(c).column().wFull().p(12).gap(10).rounded(sys.radius).bg(if (is_match_step) tk.surface_low else tk.surface).border(if (is_match_step) tk.info else tk.outline_variant).borderW(1);
            const vtop = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
            ui.text(c, if (is_match_step) "Compare the emojis" else c.print("Verification with {s}", .{v.other_user_id}), .{ .size = 13, .weight = .semibold });
            design.statusChip(c, sys, @tagName(v.phase), if (v.phase == .done) .success else if (v.phase == .cancelled) .danger else .info);
            vtop.end();
            if (is_match_step) {
                ui.text(c, c.print("Do you both see these emojis, in this order? Compare them with {s}.", .{v.other_user_id}), .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
            }
            if (v.emojis) |emojis| {
                const erow = ui.div(c).row().wFull().p(8).gap(8).wrapRows(8).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                for (emojis) |e| {
                    const cell = ui.div(c).column().px(8).py(6).itemsCenter().gap(2).rounded(design.radii.sm).bg(tk.surface_high).border(tk.outline_variant).borderW(1);
                    ui.text(c, e.symbol, .{ .size = 15, .weight = .semibold });
                    ui.text(c, e.description, .{ .size = 10, .color = tk.on_surface_variant });
                    cell.end();
                }
                erow.end();
            } else if (v.decimals) |dec| {
                const dbox = ui.div(c).row().wFull().p(10).justifyCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                ui.text(c, c.print("Or compare the numbers: {d} {d} {d}", .{ dec[0], dec[1], dec[2] }), .{ .size = 13, .weight = .semibold });
                dbox.end();
            }
            const btns = ui.div(c).row().wFull().justifyEnd().gap(6);
            if (v.phase == .received) {
                if (ui.button(c, "Accept", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .accept_request } };
                }
            } else if (v.phase == .ready) {
                if (ui.button(c, "Start", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .start_sas } };
                }
            } else if (v.phase == .start_received) {
                if (ui.button(c, "Accept", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .accept_sas } };
                }
            } else if (v.phase == .keys_exchanged) {
                if (ui.button(c, "They differ", .{ .variant = .danger, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .mismatch } };
                }
                if (ui.button(c, "They match", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .confirm } };
                }
            }
            if (v.phase != .done and v.phase != .cancelled) {
                if (ui.button(c, "Cancel", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .cancel } };
                }
            }
            btns.end();
            vbox.end();
        }
    }
    sec_card.end();

    if (e2ee.devices) |devices| if (e2ee.status == .ready) viewDevices(c, sys, devices, e2ee.device_id, &action);
    const con_card = design.sectionCard(c, sys);
    const con_row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
    const con_col = ui.div(c).column().grow().gap(2);
    ui.text(c, "Connection", .{ .size = 13, .weight = .semibold });
    ui.text(c, "Sync, encryption keys and messages that wait to be sent.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    con_col.end();
    if (ui.button(c, "Connection details", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) action = .open_connection;
    con_row.end();
    con_card.end();

    const out_card = design.sectionCard(c, sys);
    const out_row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
    const out_col = ui.div(c).column().grow().gap(2);
    ui.text(c, if (is_preview) "Exit preview session" else "Sign out of Zatrix", .{ .size = 13, .weight = .semibold });
    const blocked = if (e2ee.setup) |setup| setup.blocksSignOut() else false;
    ui.text(c, if (blocked) "Wait until the key backup is set up." else if (is_preview) "Return to the sign-in screen." else "Rooms stay stored on this device, without encryption, after you sign out.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    out_col.end();
    if (ui.button(c, if (is_preview) "Exit preview" else "Sign out", .{ .variant = .danger, .size = 12, .focusable = true, .disabled = blocked }).clicked) {
        action = .sign_out;
    }
    out_row.end();
    out_card.end();

    return action;
}

fn viewDevices(c: *ui.Context, sys: design.System, devices: []const Device, own_id: []const u8, action: *Action) void {
    const tk = sys.tokens;
    const card = design.sectionCard(c, sys);
    defer card.end();
    const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
    ui.text(c, "Your devices", .{ .size = sys.scaleFont(14), .weight = .semibold });
    if (ui.button(c, "Refresh", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) action.* = .refresh_devices;
    top.end();
    for (devices) |device| {
        design.hLine(c, tk.outline_variant);
        ui.key(c, c.print("own-device:{s}", .{device.device_id}));
        const is_this = std.mem.eql(u8, device.device_id, own_id);
        const row = ui.div(c).row().wFull().py(4).itemsCenter().gap(8).wrapRows(6);
        defer row.end();
        const info = ui.div(c).column().grow().gap(2);
        ui.text(c, design.clip(device.display_name orelse device.device_id), .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
        ui.text(c, if (is_this) c.print("{s} · This device", .{design.clip(device.device_id)}) else design.clip(device.device_id), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
        if (device.failed) ui.text(c, "That did not work. Try again.", .{ .size = 11, .color = tk.warning, .wrap = true });
        info.end();
        if (device.blocked) design.statusChip(c, sys, "Blocked", .danger) else design.statusChip(c, sys, if (device.isTrusted()) "Verified" else "Unverified", if (device.isTrusted()) .success else .warning);
        if (is_this) continue;
        if (!device.isTrusted() and !device.blocked and ui.button(c, "Verify", .{ .variant = .secondary, .size = 11, .focusable = true }).clicked) action.* = .{ .verify_device = device.device_id };
        if (ui.button(c, if (device.blocked) "Unblock" else "Block", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
            action.* = .{ .trust_device = .{ .device_id = device.device_id, .trust = if (device.blocked) .unset else .blacklisted } };
        }
    }
    ui.text(c, "Verify a device that is yours, and block one you do not know. Signing a device out needs another client.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
}

fn viewNotifications(self: *Settings, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, existing: Action) Action {
    const tk = sys.tokens;
    var action = existing;
    system: {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Notifications", .{ .size = sys.scaleFont(16), .weight = .semibold });
        const muted = tk.on_surface_variant;
        if (self.system_notifications == .unavailable) {
            ui.text(c, "Not available on this system yet", .{ .size = 12, .color = muted, .wrap = true });
            // The modes below are push rules of the account and apply to its other devices too.
            break :system;
        }
        if (self.system_notifications == .failing) {
            ui.text(c, "The notification service did not answer.", .{ .size = 12, .color = tk.warning, .wrap = true });
        }
        _ = ui.toggle(c, "Desktop notifications", &self.desktop_notifications);
        _ = ui.toggle(c, "Notification sounds", &self.notification_sounds);
        design.hLine(c, tk.outline_variant);
        ui.text(c, "What a notification shows", .{ .size = 13, .weight = .medium });
        var shows_sender = self.notification_mode >= 1;
        var shows_text = self.notification_mode == 2;
        // The text says little without who wrote it.
        if (ui.toggle(c, "Show sender name", &shows_sender)) self.notification_mode = @intFromBool(shows_sender);
        if (ui.toggle(c, "Show message preview", &shows_text)) self.notification_mode = if (shows_text) 2 else 1;
        if (self.notification_mode == 2) {
            ui.text(c, "The system may store notification text, including text of encrypted messages.", .{ .size = 12, .color = tk.warning, .wrap = true });
        }

        // An example of what a notification shows
        {
            const preview = ui.div(c).row().wFull().p(12).gap(12).itemsCenter().justifyBetween().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const left = ui.div(c).row().grow().itemsCenter().gap(10);
            const badge = ui.div(c).size(30, 30).rounded(sys.radius).bg(sys.theme.accent).center();
            ui.text(c, "Z", .{ .size = 12, .weight = .bold, .color = sys.theme.accent_text });
            badge.end();
            const text_col = ui.div(c).column().grow().gap(2);
            const prev_title: []const u8 = if (self.notification_mode == 0) "Zatrix" else "#general";
            const prev_body: []const u8 = switch (self.notification_mode) {
                1 => "New message from Morgan",
                2 => "Morgan: The new plan is in the design room.",
                else => "New message",
            };
            ui.text(c, prev_title, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
            ui.text(c, prev_body, .{ .size = 12, .color = muted, .wrap = true });
            text_col.end();
            left.end();
            ui.text(c, "Live preview", .{ .size = 11, .color = muted });
            preview.end();
        }
    }

    var has_modes = false;
    for (rooms) |r| if (r.notify_mode != null) {
        has_modes = true;
        break;
    };
    if (has_modes) {
        const sec = ui.div(c).column().wFull().gap(8);
        defer sec.end();
        ui.text(c, "Rooms", .{ .size = sys.scaleFont(16), .weight = .semibold });
        ui.text(c, "Choose for each room what notifies you.", .{ .size = 12, .color = tk.on_surface_variant });
        const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
        var shown: usize = 0;
        for (rooms) |room| {
            const current = room.notify_mode orelse continue;
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            ui.key(c, c.print("rmode:{s}", .{room.id}));
            const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().justifyBetween().gap(10).wrapRows(6);
            ui.text(c, design.clip(room.title), .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
            const pills = ui.div(c).row().gap(4).wrapRows(4);
            for (std.enums.values(PushRules.Mode)) |mode| {
                const label: []const u8 = switch (mode) {
                    .default => "Default",
                    .all => "All messages",
                    .mentions => "Mentions only",
                    .mute => "Muted",
                };
                if (design.filterPill(c, c.print("rm:{s}:{s}", .{ room.id, @tagName(mode) }), label, mode == current, sys) and mode != current) {
                    action = .{ .set_room_notifications = .{ .room_id = room.id, .mode = mode } };
                }
            }
            pills.end();
            row.end();
        }
        table.end();
    }
    return action;
}

fn viewAccessibility(_: *Settings, c: *ui.Context, sys: design.System, custom: *design.ThemeCustomization) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "Accessibility", .{ .size = sys.scaleFont(16), .weight = .semibold });
    if (ui.toggle(c, "High contrast borders", &custom.high_contrast)) c.changed = true;
    if (ui.toggle(c, "Reduce motion", &custom.reduced_motion)) c.changed = true;
    if (ui.toggle(c, "Right-to-left (RTL) layout", &custom.rtl)) c.changed = true;
}

fn viewChat(c: *ui.Context, sys: design.System, chat: *design.Chat, compact: bool) void {
    const before = chat.*;
    defer if (!std.meta.eql(before, chat.*)) {
        c.changed = true;
    };
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Writing", .{ .size = sys.scaleFont(16), .weight = .semibold });
        _ = ui.toggle(c, "Enter sends the message", &chat.enter_sends);
        hint(c, sys, if (chat.enter_sends) "Shift+Enter starts a new line." else "Ctrl+Enter sends. Enter starts a new line.");
    }
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Messages", .{ .size = sys.scaleFont(16), .weight = .semibold });
        _ = ui.toggle(c, "Show avatars", &chat.avatars);
        _ = ui.toggle(c, "Group messages of the same author", &chat.grouped);
        _ = ui.toggle(c, "Format Markdown", &chat.markdown);
        hint(c, sys, "Bold, lists, code, quotes and links. Otherwise texts show as they were typed.");
        _ = ui.toggle(c, "Show actions under the pointer", &chat.hover_actions);
        hint(c, sys, "They are always in the menu of a message: right-click it.");
    }
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Pictures", .{ .size = sys.scaleFont(16), .weight = .semibold });
        _ = ui.toggle(c, "Load pictures automatically", &chat.auto_pictures);
        hint(c, sys, "Up to 8 MB each, once they are in view.");
        choice(c, sys, "Largest size", &.{ "Small", "Medium", "Large" }, &chat.picture_size, compact);
    }
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Time", .{ .size = sys.scaleFont(16), .weight = .semibold });
        choice(c, sys, "Clock", &.{ "24 hours", "12 hours" }, &chat.clock.hours, compact);
        choice(c, sys, "Time zone", &.{ "This computer", "UTC" }, &chat.clock.zone, compact);
    }
}

fn hint(c: *ui.Context, sys: design.System, text: []const u8) void {
    ui.text(c, text, .{ .size = 12, .color = sys.tokens.on_surface_variant, .wrap = true });
}

/// One of the values of an enum, whose names are in its order.
fn choice(c: *ui.Context, sys: design.System, label: []const u8, names: []const []const u8, value: anytype, compact: bool) void {
    const row = if (compact) ui.div(c).column().wFull().gap(6) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
    defer row.end();
    ui.text(c, label, .{ .size = 13, .color = sys.theme.text });
    ui.key(c, label);
    var index: usize = @backingInt(value.*);
    if (ui.segmented(c, names, &index)) value.* = @fromBackingInt(@intCast(index));
}

fn viewShortcuts(_: *Settings, c: *ui.Context, sys: design.System) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "Keyboard shortcuts", .{ .size = sys.scaleFont(16), .weight = .semibold });
    const shortcuts = [_][2][]const u8{
        .{ "Quick switcher", "Ctrl+K" },
        .{ "Previous / next room", "Alt+Up / Alt+Down" },
        .{ "Previous / next unread room", "Alt+Shift+Up / Down" },
        .{ "Mention a member", "@" },
        .{ "Command palette", "Ctrl+Shift+P" },
        .{ "Search messages", "Ctrl+F" },
        .{ "Filter rooms", "Ctrl+Shift+F" },
        .{ "Open settings", "Ctrl+," },
        .{ "Close what is open", "Escape" },
        .{ "Edit your last message (nothing typed)", "Up" },
    };
    for (shortcuts, 0..) |pair, i| {
        if (i > 0) design.hLine(c, sys.tokens.outline_variant);
        const row = ui.div(c).row().wFull().itemsCenter().justifyBetween().py(4);
        ui.text(c, pair[0], .{ .size = 13, .color = sys.theme.text });
        design.kbdTag(c, sys, pair[1]);
        row.end();
    }
}

fn viewPrivacy(self: *Settings, c: *ui.Context, sys: design.System) void {
    const tk = sys.tokens;
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "Privacy", .{ .size = sys.scaleFont(16), .weight = .semibold });
    _ = ui.toggle(c, "Send read receipts", &self.send_read_receipts);
    _ = ui.toggle(c, "Show typing indicators", &self.show_typing);
    _ = ui.toggle(c, "Link previews", &self.show_link_previews);
    if (self.show_link_previews) _ = ui.toggle(c, "Link previews in encrypted rooms", &self.encrypted_link_previews);
    ui.text(c, "Your homeserver opens the linked page, not this device. In an encrypted room, it learns the link that way.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
}
