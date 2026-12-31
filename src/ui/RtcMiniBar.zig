//! The call in a small bar, while something else is on the screen. Draw it before any dialog, so that a dialog
//! covers it and takes its keys.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const badge = @import("RtcRoomBadge.zig");
const RtcSession = @import("../calls/RtcSession.zig");

pub const height: f32 = 48;
const margin: f32 = 8;

pub const Action = enum { return_to_call, leave };

/// `top` is where the header of the page ends, as the composer is at the bottom.
pub fn view(c: *ui.Context, sys: design.System, session: *RtcSession, top: f32) ?Action {
    const room = session.room orelse return null;
    const tk = sys.tokens;
    const w = @min(320, c.size.w - 2 * margin);
    var action: ?Action = null;
    ui.key(c, "rtc-mini-bar");
    // Under the lists of the composer and all dialogs.
    const bar = ui.div(c).fixed().offset(c.size.w - w - margin, top + margin).size(w, height).layer(5).row().itemsCenter().gap(6).px(8)
        .rounded(design.radii.lg).bg(tk.surface_low).border(tk.outline_variant).borderW(1).shadowLg().occlude();
    defer bar.end();
    {
        ui.key(c, "rtc-return");
        const words = ui.div(c).row().grow().minW(0).itemsCenter().gap(8).px(4).py(4).rounded(sys.radius_sm).hover(tk.surface_high).control();
        defer words.end();
        const count = badge.countText(c, sys, session.roster.summary());
        const status = switch (session.machine.state) {
            .connected => count orelse sys.t("In the call"),
            .reconnecting => sys.t("Reconnecting…"),
            .leaving => sys.t("Leaving…"),
            else => sys.t("Joining…"),
        };
        ui.access.describe(c, words.index, .{ .role = .button, .label = sys.fmt(c, "Return to the call in {s}, {s}", .{ room.name, status }) });
        if (c.interact(words.index, .{ .focusable = true }).clicked) action = .return_to_call;
        badge.icon(c, .call_room, 18, design.toneColors(sys, .success).fg);
        const lines = ui.div(c).column().grow().minW(0).gap(1);
        defer lines.end();
        ui.text(c, room.name, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, status, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
    }
    if (badge.microphoneButton(c, sys, "rtc-mini-mute", session.microphone, 32)) session.setMicrophone(!session.microphone);
    if (badge.button(c, sys, "rtc-mini-leave", .{ .call = .hang_up }, .danger, 32, sys.t("Leave the call"))) action = .leave;
    return action;
}

/// Call controls docked in one compact row right above the user bar, like Discord.
/// When the sidebar is narrow, camera and screen-share fold into a compact overflow menu.
pub fn dock(c: *ui.Context, sys: design.System, session: *RtcSession, menu_at: *?ui.Rect, width: f32) ?Action {
    const room = session.room orelse {
        menu_at.* = null;
        return null;
    };
    const tk = sys.tokens;
    var action: ?Action = null;
    const is_compact = width < 252;
    if (!is_compact) menu_at.* = null;

    design.hLine(c, tk.outline_variant);
    ui.key(c, "rtc-call-dock");
    const box = ui.div(c).row().wFull().px(8).py(6).itemsCenter().gap(4).bg(tk.surface_lowest);
    defer box.end();

    const tone = switch (session.machine.state) {
        .connected => design.toneColors(sys, .success),
        .reconnecting => design.toneColors(sys, .warning),
        else => design.toneColors(sys, .neutral),
    };
    const count = badge.countText(c, sys, session.roster.summary());
    const status = switch (session.machine.state) {
        .connected => count orelse sys.t("Voice connected"),
        .reconnecting => sys.t("Reconnecting…"),
        .leaving => sys.t("Leaving…"),
        else => sys.t("Joining…"),
    };

    {
        ui.key(c, "rtc-return");
        const words = ui.div(c).column().grow().minW(0).px(4).py(2).gap(1).rounded(sys.radius_sm).hover(tk.surface_high).control();
        defer words.end();
        ui.access.describe(c, words.index, .{ .role = .button, .label = sys.fmt(c, "Return to the call in {s}, {s}", .{ room.name, status }) });
        if (c.interact(words.index, .{ .focusable = true }).clicked) action = .return_to_call;
        {
            const state_row = ui.div(c).row().wFull().itemsCenter().gap(4);
            defer state_row.end();
            badge.icon(c, .call_room, 13, tone.fg);
            ui.text(c, status, .{ .size = sys.size(.caption), .weight = .semibold, .color = tone.fg, .truncate = .ellipsis });
        }
        ui.text(c, room.name, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
    }

    {
        const controls = ui.div(c).row().itemsCenter().gap(4);
        defer controls.end();
        if (badge.microphoneButton(c, sys, "rtc-mini-mute", session.microphone, 28)) session.setMicrophone(!session.microphone);
        if (!is_compact) {
            if (badge.button(c, sys, "rtc-mini-camera", .{ .call = if (session.camera) .camera else .camera_off }, if (session.camera) .on else .off, 28, if (session.camera) sys.t("Turn the camera off") else sys.t("Turn the camera on"))) session.setCamera(!session.camera);
            if (session.machine.state == .connected) {
                if (badge.button(c, sys, "rtc-mini-share", .{ .app = .monitor }, if (session.sharing) .danger else .on, 28, if (session.sharing) sys.t("Stop sharing the screen") else sys.t("Share the screen"))) session.setSharing(!session.sharing);
            }
        } else {
            const more_idx: u32 = @intCast(c.nodes.items.len);
            if (badge.button(c, sys, "rtc-mini-more", .{ .app = .more }, .on, 28, sys.t("Call controls"))) {
                if (menu_at.* != null) {
                    menu_at.* = null;
                } else {
                    const node_id = c.node(more_idx).id;
                    menu_at.* = c.rects.get(node_id) orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y };
                }
            }
        }
        if (badge.button(c, sys, "rtc-mini-leave", .{ .call = .hang_up }, .danger, 28, sys.t("Leave the call"))) {
            menu_at.* = null;
            action = .leave;
        }
    }

    if (menu_at.*) |at| {
        if (c.shortcut(.{ .key = ui.Shortcut.escape })) {
            menu_at.* = null;
            c.changed = true;
            return action;
        }
        const entries = if (session.machine.state == .connected) [_]design.MenuEntry{
            .{ .label = if (session.camera) sys.t("Turn the camera off") else sys.t("Turn the camera on"), .icon = if (session.camera) .video else .video_off, .is_current = session.camera },
            .{ .label = if (session.sharing) sys.t("Stop sharing the screen") else sys.t("Share the screen"), .icon = .monitor, .is_current = session.sharing },
            .{ .label = sys.t("Show the call"), .icon = .expand, .apart = true },
        } else [_]design.MenuEntry{
            .{ .label = if (session.camera) sys.t("Turn the camera off") else sys.t("Turn the camera on"), .icon = if (session.camera) .video else .video_off, .is_current = session.camera },
            .{ .label = sys.t("Show the call"), .icon = .expand, .apart = true },
            .{ .label = "", .icon = .more },
        };
        const count_entries: usize = if (session.machine.state == .connected) 3 else 2;
        const menu_h: f32 = 16 + @as(f32, @floatFromInt(count_entries)) * 34 + 9;
        const pop = design.popover(c, sys, "rtc-dock-menu", at, @min(220, c.size.w - 16), menu_h);
        defer pop.end();
        const list = ui.div(c).column().wFull().p(6).gap(2);
        defer list.end();
        var picked = false;
        for (entries[0..count_entries], 0..) |entry, idx| {
            if (entry.apart) design.hLine(c, tk.outline_variant);
            ui.key(c, c.print("rtc-menu:{d}", .{idx}));
            const row = ui.div(c).row().wFull().h(34).px(10).gap(10).itemsCenter().rounded(sys.radius_sm).hover(tk.surface_highest).control();
            defer row.end();
            ui.access.describe(c, row.index, .{ .role = .button, .label = entry.label, .selected = entry.is_current });
            if (entry.icon) |kind| design.icon(c, kind, 15, if (entry.is_current) sys.theme.accent else tk.on_surface_variant);
            ui.text(c, entry.label, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
            if (c.interact(row.index, .{ .focusable = true }).clicked) {
                picked = true;
                switch (idx) {
                    0 => session.setCamera(!session.camera),
                    1 => {
                        if (session.machine.state == .connected) session.setSharing(!session.sharing) else action = .return_to_call;
                    },
                    else => action = .return_to_call,
                }
            }
        }
        if (picked or pop.beside) {
            menu_at.* = null;
            c.changed = true;
        }
    }
    return action;
}
