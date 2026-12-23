const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Settings = @This();

pub const Tab = enum(usize) {
    appearance = 0,
    account = 1,
    notifications = 2,
    accessibility = 3,
    shortcuts = 4,
    privacy = 5,

    fn label(self: Tab) []const u8 {
        return switch (self) {
            .appearance => "Appearance & theme",
            .account => "Account & E2EE security",
            .notifications => "Notifications",
            .accessibility => "Accessibility & layout",
            .shortcuts => "Keyboard shortcuts",
            .privacy => "Privacy",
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
recovery_key: ui.TextBuffer = .{},

const all_tabs = [_]Tab{ .appearance, .account, .notifications, .accessibility, .shortcuts, .privacy };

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
        if (self.saved_notice) {
            design.statusChip(c, sys, "Saved", .success);
        }
        if (!compact and ui.button(c, "Reset defaults", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            preset.* = 0;
            custom.reset();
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
        .notifications => self.viewNotifications(c, sys),
        .accessibility => self.viewAccessibility(c, sys, custom),
        .shortcuts => self.viewShortcuts(c, sys),
        .privacy => self.viewPrivacy(c, sys),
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

        // Active SAS verifications
        for (e2ee.verifications, 0..) |v, idx| {
            design.hLine(c, tk.outline_variant);
            ui.key(c, c.print("ver:{d}", .{idx}));
            const vbox = ui.div(c).column().wFull().p(10).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const vtop = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            ui.text(c, c.print("Verification with {s}", .{v.other_user_id}), .{ .size = 12, .weight = .semibold });
            design.statusChip(c, sys, @tagName(v.phase), if (v.phase == .done) .success else if (v.phase == .cancelled) .danger else .info);
            vtop.end();
            if (v.emojis) |emojis| {
                const erow = ui.div(c).row().wFull().gap(8).wrapRows(6);
                for (emojis) |e| {
                    design.badge(c, c.print("{s} {s}", .{ e.symbol, e.description }), tk.surface_high, sys.theme.text, tk.outline_variant);
                }
                erow.end();
            } else if (v.decimals) |dec| {
                ui.text(c, c.print("Decimals: {d} · {d} · {d}", .{ dec[0], dec[1], dec[2] }), .{ .size = 12, .weight = .semibold });
            }
            const btns = ui.div(c).row().gap(6);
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
                if (ui.button(c, "They match", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .confirm } };
                }
                if (ui.button(c, "Mismatch", .{ .variant = .danger, .size = 11, .focusable = true }).clicked) {
                    action = .{ .verification_step = .{ .user_id = v.other_user_id, .flow_id = v.flow_id, .step = .mismatch } };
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

        // Recovery key input (secret-scrubbed)
        design.hLine(c, tk.outline_variant);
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

fn viewNotifications(self: *Settings, c: *ui.Context, sys: design.System) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "Notifications", .{ .size = sys.scaleFont(16), .weight = .semibold });
    const muted = sys.tokens.on_surface_variant;
    if (self.system_notifications == .unavailable) {
        ui.text(c, "Not available on this system yet", .{ .size = 12, .color = muted, .wrap = true });
        return;
    }
    if (self.system_notifications == .failing) {
        ui.text(c, "The notification service did not answer.", .{ .size = 12, .color = sys.tokens.warning, .wrap = true });
    }
    _ = ui.toggle(c, "Desktop notifications", &self.desktop_notifications);
    _ = ui.toggle(c, "Notification sounds", &self.notification_sounds);
    design.hLine(c, sys.tokens.outline_variant);
    ui.text(c, "Notification content privacy", .{ .size = 13, .weight = .medium });
    _ = ui.segmented(c, &.{ "Generic alert", "Sender & room", "Full content" }, &self.notification_mode);
    if (self.notification_mode == 2) {
        ui.text(c, "The system may store notification text, including text of encrypted messages.", .{ .size = 12, .color = sys.tokens.warning, .wrap = true });
    }
    ui.text(c, "These choices last until you close Zatrix.", .{ .size = 11, .color = muted, .wrap = true });
}

fn viewAccessibility(_: *Settings, c: *ui.Context, sys: design.System, custom: *design.ThemeCustomization) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "Accessibility & layout", .{ .size = sys.scaleFont(16), .weight = .semibold });
    if (ui.toggle(c, "High contrast borders", &custom.high_contrast)) c.changed = true;
    if (ui.toggle(c, "Reduce motion", &custom.reduced_motion)) c.changed = true;
    if (ui.toggle(c, "Right-to-left (RTL) layout", &custom.rtl)) c.changed = true;
}

fn viewShortcuts(_: *Settings, c: *ui.Context, sys: design.System) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "Keyboard shortcuts", .{ .size = sys.scaleFont(16), .weight = .semibold });
    const shortcuts = [_][2][]const u8{
        .{ "Quick switcher", "Ctrl+K" },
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
        ui.text(c, "Preview active", .{ .size = 11, .weight = .medium, .color = tk.success });
        sample.end();
    }
}
