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

/// Call controls docked in the sidebar right above the user bar, like Discord.
pub fn dock(c: *ui.Context, sys: design.System, session: *RtcSession) ?Action {
    const room = session.room orelse return null;
    const tk = sys.tokens;
    var action: ?Action = null;
    design.hLine(c, tk.outline_variant);
    ui.key(c, "rtc-call-dock");
    const box = ui.div(c).column().wFull().px(10).py(8).gap(6).bg(tk.surface_lowest);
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
        const top = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer top.end();
        {
            ui.key(c, "rtc-return");
            const words = ui.div(c).column().grow().minW(0).px(4).py(2).gap(1).rounded(sys.radius_sm).hover(tk.surface_high).control();
            defer words.end();
            ui.access.describe(c, words.index, .{ .role = .button, .label = sys.fmt(c, "Return to the call in {s}, {s}", .{ room.name, status }) });
            if (c.interact(words.index, .{ .focusable = true }).clicked) action = .return_to_call;
            {
                const state_row = ui.div(c).row().wFull().itemsCenter().gap(5);
                defer state_row.end();
                badge.icon(c, .call_room, 14, tone.fg);
                ui.text(c, status, .{ .size = sys.size(.caption), .weight = .semibold, .color = tone.fg, .truncate = .ellipsis });
            }
            ui.text(c, room.name, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
        }
        if (badge.button(c, sys, "rtc-mini-leave", .{ .call = .hang_up }, .danger, 30, sys.t("Leave the call"))) action = .leave;
    }

    {
        const controls = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer controls.end();
        if (badge.microphoneButton(c, sys, "rtc-mini-mute", session.microphone, 30)) session.setMicrophone(!session.microphone);
        if (badge.button(c, sys, "rtc-mini-camera", .{ .call = if (session.camera) .camera else .camera_off }, if (session.camera) .on else .off, 30, if (session.camera) sys.t("Turn the camera off") else sys.t("Turn the camera on"))) session.setCamera(!session.camera);
        if (session.machine.state == .connected) {
            if (badge.button(c, sys, "rtc-mini-share", .{ .app = .monitor }, if (session.sharing) .danger else .on, 30, if (session.sharing) sys.t("Stop sharing the screen") else sys.t("Share the screen"))) session.setSharing(!session.sharing);
        }
    }
    return action;
}
