const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const PushRules = @import("../client/PushRules.zig");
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
            .appearance => "Appearance & theme",
            .account => "Account & E2EE security",
            .notifications => "Notifications",
            .accessibility => "Accessibility & layout",
            .shortcuts => "Keyboard shortcuts",
            .privacy => "Privacy",
            .chat => "Chat",
        };
    }

    fn shortLabel(self: Tab) []const u8 {
        return switch (self) {
            .appearance => "Appearance",
            .account => "Security",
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
    cross_signing: ?Inbox.Crypto.CrossSigningStatus = null,
    backup_version: ?[]const u8 = null,
    backup_total: usize = 0,
    backup_backed_up: usize = 0,
    backup_replaced: bool = false,
    notice: ?[]const u8 = null,
    rooms: []const Inbox.Room = &.{},
};

pub const Action = union(enum) {
    none,
    close,
    sign_out,
    retry_crypto,
    refresh_e2ee,
    request_self_verification,
    verification_step: struct {
        user_id: []const u8,
        flow_id: []const u8,
        step: Inbox.Crypto.VerificationAction,
    },
    recover_backup: []const u8,
    set_room_notifications: struct {
        room_id: []const u8,
        mode: PushRules.Mode,
    },
};

tab: Tab = .appearance,
desktop_notifications: bool = true,
notification_sounds: bool = true,
notification_mode: usize = 0,
/// Set by the workspace from the notification adapter.
system_notifications: enum { available, unavailable, failing } = .unavailable,
send_read_receipts: bool = true,
show_typing: bool = true,
link_previews: bool = false,
saved_notice: bool = false,
/// The choices could not be written to disk.
save_failed: bool = false,
recovery_key: ui.TextBuffer = .{},

const all_tabs = [_]Tab{ .appearance, .chat, .account, .notifications, .accessibility, .shortcuts, .privacy };

/// What outlives the session and the program.
pub const Choices = struct {
    desktop_notifications: bool = true,
    notification_sounds: bool = true,
    notification_mode: usize = 0,
    send_read_receipts: bool = true,
    show_typing: bool = true,
    link_previews: bool = false,
};

pub fn choices(self: *const Settings) Choices {
    var now: Choices = .{};
    inline for (comptime std.meta.fieldNames(Choices)) |name| @field(now, name) = @field(self, name);
    return now;
}

pub fn choose(self: *Settings, next: Choices) void {
    inline for (comptime std.meta.fieldNames(Choices)) |name| @field(self, name) = @field(next, name);
}

pub fn deinit(self: *Settings) void {
    std.crypto.secureZero(u8, @constCast(self.recovery_key.text()));
    self.recovery_key.deinit();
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

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    // Header
    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (design.iconButton(c, "settings-back", .chevron_left, false, sys, "Back to workspace")) {
            action = .close;
        }
        ui.text(c, c.print("Settings / {s}", .{self.tab.label()}), .{ .size = sys.scaleFont(14), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        if (self.save_failed) {
            design.statusChip(c, sys, "Not saved on this device", .warning);
        } else if (self.saved_notice) {
            design.statusChip(c, sys, "Saved", .success);
        }
        if (!compact and ui.button(c, "Reset defaults", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            preset.* = 0;
            custom.reset();
            // Not what others may see of the user, which nobody expects to change here.
            self.choose(.{ .send_read_receipts = self.send_read_receipts, .show_typing = self.show_typing });
            self.saved_notice = false;
            c.changed = true;
        }
        if (ui.button(c, "Done", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) {
            action = .close;
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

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

    const body = ui.div(c).row().wFull().grow();
    defer body.end();

    // Category sidebar on desktop
    if (!compact) {
        const nav = ui.div(c).column().w(230).hFull().bg(tk.surface_low).p(10).gap(4);
        for (all_tabs) |t| {
            ui.key(c, c.print("stab:{s}", .{@tagName(t)}));
            const active = self.tab == t;
            var item = ui.div(c).row().wFull().px(10).py(8).gap(9).itemsCenter().rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).hover(tk.surface_high).control();
            if (active) item = item.border(tk.outline_variant).borderW(1);
            design.icon(c, t.iconKind(), 15, if (active) sys.theme.text else tk.on_surface_variant);
            ui.text(c, t.shortLabel(), .{ .size = 13, .weight = if (active) .semibold else .medium, .color = if (active) sys.theme.text else tk.on_surface_variant });
            item.end();
            if (item.clicked()) {
                self.tab = t;
                self.saved_notice = false;
            }
        }
        ui.spacer(c);
        design.hLine(c, tk.outline_variant);
        const foot = ui.div(c).column().wFull().pt(8).gap(2);
        ui.text(c, user_id, .{ .size = 12, .weight = .medium, .truncate = .ellipsis });
        ui.text(c, if (is_preview) "Preview session" else "Active session", .{ .size = 11, .color = tk.on_surface_variant });
        foot.end();
        nav.end();
        design.vLine(c, tk.outline_variant);
    }

    // Active settings panel
    const scroll = ui.div(c).column().grow().hFull().scrollY().p(if (compact) 14 else 24).gap(20);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(760).gap(20);
    defer inner.end();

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

    return action;
}

fn viewAppearance(self: *Settings, c: *ui.Context, sys: design.System, preset: *usize, custom: *design.ThemeCustomization, compact: bool) void {
    const tk = sys.tokens;

    // Presets
    {
        const sec = ui.div(c).column().wFull().gap(10);
        const hdr = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, "Theme preset", .{ .size = sys.scaleFont(16), .weight = .semibold });
        if (custom.isCustom()) design.statusChip(c, sys, "Custom", .info);
        hdr.end();
        ui.text(c, "Switch between Mono (default dark grayscale), Paper (warm light), and Cobalt (slate-navy blue accent).", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });

        const grid = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().gap(10);
        const descs = [_][]const u8{ "Default dark grayscale", "Crisp warm light mode", "Deep slate with blue accent" };
        for (design.presets, 0..) |p, idx| {
            ui.key(c, c.print("preset:{d}", .{idx}));
            const selected = preset.* == idx;
            const card = ui.div(c).column().grow().p(12).gap(6).rounded(sys.radius).bg(if (selected) tk.surface_high else tk.surface_low).border(if (selected) sys.theme.accent else tk.outline_variant).borderW(if (selected) 2 else 1).hover(tk.surface_high).control();
            const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            ui.text(c, p.name, .{ .size = 13, .weight = .semibold, .color = sys.theme.text });
            ui.div(c).size(14, 14).roundedFull().bg(p.theme.accent).border(p.theme.border).borderW(1).end();
            top.end();
            ui.text(c, descs[idx], .{ .size = 11, .color = tk.on_surface_variant });
            card.end();
            if (card.clicked()) {
                preset.* = idx;
                self.saved_notice = true;
                c.changed = true;
            }
        }
        grid.end();
        sec.end();
    }

    design.hLine(c, tk.outline_variant);

    // Accent override swatches
    {
        const sec = ui.div(c).column().wFull().gap(8);
        ui.text(c, "Accent color override", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const row = ui.div(c).row().wFull().gap(8).wrapRows(6);
        for (design.accent_swatches, 0..) |sw, idx| {
            ui.key(c, c.print("accent:{d}", .{idx}));
            const active = custom.accent_swatch == idx;
            const chip = ui.div(c).row().px(10).py(6).gap(6).itemsCenter().rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).border(if (active) sys.theme.accent else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
            const dot_color = sw.color orelse design.presets[preset.*].theme.accent;
            ui.div(c).size(12, 12).roundedFull().bg(dot_color).border(tk.outline_variant).borderW(1).end();
            ui.text(c, sw.name, .{ .size = 12, .weight = if (active) .semibold else .medium });
            chip.end();
            if (chip.clicked()) {
                custom.accent_swatch = idx;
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
            ui.text(c, "Message density", .{ .size = 13, .weight = .semibold });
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
        ui.text(c, "Text size scale", .{ .size = 13, .weight = .semibold });
        ui.text(c, c.print("{d}px", .{@as(i32, @intFromFloat(@round(13.0 * custom.font_scale)))}), .{ .size = 12, .color = tk.on_surface_variant });
        top.end();
        if (ui.slider(c, &custom.font_scale, .{ .min = 0.85, .max = 1.25, .width = .fill })) {
            self.saved_notice = true;
            c.changed = true;
        }
        card.end();
    }

    // Live Workspace Preview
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
        previewMsg(c, sys, "ER", "Elena Rostova", "14:08", "Pushed the 0.3 timeline anchor fix to main.");
        {
            const div = ui.div(c).row().wFull().itemsCenter().gap(8);
            ui.div(c).grow().h(1).bg(tk.mention).end();
            ui.text(c, "NEW", .{ .size = 10, .weight = .semibold, .color = tk.mention });
            ui.div(c).grow().h(1).bg(tk.mention).end();
            div.end();
        }
        previewMsg(c, sys, "AR", "Alex Rivera", "14:21", "Checking the Paper preset in daylight.");
        pm.end();
        design.hLine(c, tk.outline_variant);
        {
            const pc = ui.div(c).row().wFull().px(12).py(8).itemsCenter().justifyBetween().gap(8).bg(tk.surface);
            ui.text(c, "Message #general...", .{ .size = 12, .color = tk.on_surface_variant, .truncate = .ellipsis });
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
    self: *Settings,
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
    const row = ui.div(c).row().wFull().itemsCenter().gap(14);
    const av = ui.div(c).size(48, 48).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
    design.icon(c, .users, 20, sys.theme.text);
    av.end();
    const info = ui.div(c).column().grow().gap(3);
    ui.text(c, user_id, .{ .size = sys.scaleFont(15), .weight = .semibold, .truncate = .ellipsis });
    ui.text(c, if (is_preview) "Offline UI preview account" else "Signed-in Matrix account", .{ .size = 12, .color = tk.on_surface_variant });
    info.end();
    row.end();
    card.end();

    // E2EE & device verification
    const sec_card = design.sectionCard(c, sys);
    const sec_hdr = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
    ui.text(c, "End-to-end encryption & verification", .{ .size = sys.scaleFont(14), .weight = .semibold });
    const chip: struct { []const u8, design.Tone } = if (is_preview)
        .{ "Preview", .neutral }
    else switch (e2ee.status) {
        .ready => .{ "E2EE ready", .success },
        .closed => .{ "Initializing", .info },
        .locked => .{ "Keyring locked", .warning },
        .failed => .{ "Store error", .danger },
        .disabled => .{ "Crypto disabled", .warning },
    };
    design.statusChip(c, sys, chip[0], chip[1]);
    sec_hdr.end();

    if (e2ee.notice) |msg| {
        ui.text(c, msg, .{ .size = 12, .color = tk.info, .wrap = true });
    }

    if (is_preview) {
        ui.text(c, "Sign in with a Matrix account to verify devices, inspect cross-signing, and recover encrypted history.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    } else if (e2ee.status == .disabled) {
        ui.text(c, "Built without -Dcrypto=true. Rebuild with -Dcrypto=true to enable E2EE, SAS verification, and key backup.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    } else if (e2ee.status == .locked or e2ee.status == .failed) {
        ui.text(c, "Unlock the OS secret store and retry to open this device's encryption keys.", .{ .size = 12, .color = tk.warning, .wrap = true });
        if (ui.button(c, "Retry unlock", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) {
            action = .retry_crypto;
        }
    } else if (e2ee.status == .ready) {
        // Cross-signing & backup summary
        const summary_row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8).wrapRows(6);
        const cs_text = if (e2ee.cross_signing) |cs|
            if (cs.is_complete) "Cross-signing complete" else "Cross-signing incomplete"
        else
            "Cross-signing status not loaded";
        ui.text(c, cs_text, .{ .size = 12, .color = tk.on_surface_variant });
        const act_row = ui.div(c).row().gap(6);
        if (ui.button(c, "Refresh status", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .refresh_e2ee;
        }
        if (ui.button(c, "Verify this device", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) {
            action = .request_self_verification;
        }
        act_row.end();
        summary_row.end();

        if (e2ee.backup_version) |ver| {
            ui.text(c, c.print("Room key backup v{s} · {d}/{d} keys backed up", .{ ver, e2ee.backup_backed_up, e2ee.backup_total }), .{ .size = 12, .color = tk.success });
        } else if (e2ee.backup_replaced) {
            ui.text(c, "Key backup was replaced by another device. Recover with your recovery key below.", .{ .size = 12, .color = tk.warning, .wrap = true });
        }

        // Active SAS verifications (Stitch Verify Device — Emoji Match card)
        for (e2ee.verifications, 0..) |v, idx| {
            design.hLine(c, tk.outline_variant);
            ui.key(c, c.print("ver:{d}", .{idx}));
            const is_match_step = v.phase == .keys_exchanged;
            const vbox = ui.div(c).column().wFull().p(12).gap(10).rounded(sys.radius).bg(if (is_match_step) tk.surface_low else tk.surface).border(if (is_match_step) tk.info else tk.outline_variant).borderW(1);
            const vtop = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
            ui.text(c, if (is_match_step) "Verify Device — Emoji Match" else c.print("Verification with {s}", .{v.other_user_id}), .{ .size = 13, .weight = .semibold });
            design.statusChip(c, sys, @tagName(v.phase), if (v.phase == .done) .success else if (v.phase == .cancelled) .danger else .info);
            vtop.end();
            if (is_match_step) {
                ui.text(c, c.print("Confirm these symbols match what is displayed for {s}:", .{v.other_user_id}), .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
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
                ui.text(c, c.print("Decimals: {d} · {d} · {d}", .{ dec[0], dec[1], dec[2] }), .{ .size = 13, .weight = .semibold });
                dbox.end();
            }
            const btns = ui.div(c).row().wFull().justifyEnd().gap(6);
            if (v.phase == .received) {
                if (ui.button(c, "Accept", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .accept_request } };
                }
            } else if (v.phase == .ready) {
                if (ui.button(c, "Start SAS", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .start_sas } };
                }
            } else if (v.phase == .start_received) {
                if (ui.button(c, "Accept SAS", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .accept_sas } };
                }
            } else if (v.phase == .keys_exchanged) {
                if (ui.button(c, "Mismatch", .{ .variant = .danger, .size = 11, .focusable = true }).clicked) {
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

        // Message History Recovery (secret-scrubbed)
        design.hLine(c, tk.outline_variant);
        {
            const rec_hdr = ui.div(c).column().wFull().gap(2);
            ui.text(c, "Message History Recovery", .{ .size = 13, .weight = .semibold });
            ui.text(c, "Restore older messages on new devices using your recovery key.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
            rec_hdr.end();
        }
        const rec_submitted = sys.field(c, &self.recovery_key, "Key backup recovery key", "EsT... recovery key", true);
        const rec_clicked = ui.button(c, "Recover encrypted history", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked;
        if (rec_submitted or rec_clicked) {
            const key = std.mem.trim(u8, self.recovery_key.text(), " \t\r\n");
            if (key.len > 0) action = .{ .recover_backup = key };
        }
    }
    sec_card.end();

    const out_card = design.sectionCard(c, sys);
    const out_row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
    const out_col = ui.div(c).column().grow().gap(2);
    ui.text(c, if (is_preview) "Exit preview session" else "Sign out of Zatrix", .{ .size = 13, .weight = .semibold });
    ui.text(c, if (is_preview) "Return to the sign-in screen." else "Local unencrypted room cache stays on disk after sign-out.", .{ .size = 12, .color = tk.on_surface_variant });
    out_col.end();
    if (ui.button(c, if (is_preview) "Exit preview" else "Sign out", .{ .variant = .danger, .size = 12, .focusable = true }).clicked) {
        action = .sign_out;
    }
    out_row.end();
    out_card.end();

    return action;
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
        ui.text(c, "Notification content privacy", .{ .size = 13, .weight = .medium });
        _ = ui.segmented(c, &.{ "Generic alert", "Sender & room", "Full content" }, &self.notification_mode);
        if (self.notification_mode == 2) {
            ui.text(c, "The system may store notification text, including text of encrypted messages.", .{ .size = 12, .color = tk.warning, .wrap = true });
        }

        // Stitch Live Notification Preview card reflecting active privacy mode
        {
            const preview = ui.div(c).row().wFull().p(12).gap(12).itemsCenter().justifyBetween().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const left = ui.div(c).row().grow().itemsCenter().gap(10);
            const badge = ui.div(c).size(30, 30).rounded(sys.radius).bg(sys.theme.accent).center();
            ui.text(c, "Z", .{ .size = 12, .weight = .bold, .color = sys.theme.accent_text });
            badge.end();
            const text_col = ui.div(c).column().grow().gap(2);
            const prev_title: []const u8 = if (self.notification_mode == 0) "Zatrix" else "#general";
            const prev_body: []const u8 = switch (self.notification_mode) {
                1 => "New message from Elena Rostova",
                2 => "Elena Rostova: Updated the Q4 workspace milestones.",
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

    // Stitch Per-Room Modes list backed by synced push rule modes
    var has_modes = false;
    for (rooms) |r| if (r.notify_mode != null) {
        has_modes = true;
        break;
    };
    if (has_modes) {
        const sec = ui.div(c).column().wFull().gap(8);
        defer sec.end();
        ui.text(c, "Per-Room Modes", .{ .size = sys.scaleFont(16), .weight = .semibold });
        ui.text(c, "Override global notification behavior for individual rooms.", .{ .size = 12, .color = tk.on_surface_variant });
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
    ui.text(c, "Accessibility & layout", .{ .size = sys.scaleFont(16), .weight = .semibold });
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
        .{ "Focus room filter", "Ctrl+Shift+F" },
        .{ "Open settings", "Ctrl+," },
        .{ "Close active overlay / panel", "Escape" },
        .{ "Edit previous message (empty composer)", "ArrowUp" },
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
    _ = ui.toggle(c, "Inline link previews", &self.link_previews);
    if (self.link_previews) {
        const sample = ui.div(c).row().wFull().p(10).gap(12).itemsCenter().justifyBetween().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        const col = ui.div(c).column().grow().gap(2);
        ui.text(c, "zatrix.dev/roadmap", .{ .size = 11, .color = tk.on_surface_variant });
        ui.text(c, "Zatrix Desktop Release Notes", .{ .size = 12, .weight = .medium, .truncate = .ellipsis });
        col.end();
        ui.text(c, "Example", .{ .size = 11, .weight = .medium, .color = tk.on_surface_variant });
        sample.end();
    }
}
