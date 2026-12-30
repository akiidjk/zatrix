//! A call of two over the whole window: the pictures, how the call is doing, and its controls. The end
//! of the call is always in reach.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const i18n = @import("../i18n.zig");
const Controller = @import("../calls/Controller.zig");
const DirectCall = @import("../calls/DirectCall.zig");
const CallHistory = @import("../client/CallHistory.zig");
const CallSettings = @import("CallSettings.zig");
const VideoTile = @import("VideoTile.zig");
const initialOf = @import("../Workspace.zig").initial;
const CallView = @This();
const Text = []const u8;

/// Under the dialogs, over everything else.
pub const layer = 9;
const bar_h = 48;
const controls_h = 84;

/// The button of the open device list.
devices_at: ?ui.Rect = null,

/// Takes the keyboard while the call fills the window. False if it does not.
pub fn keys(self: *CallView, c: *ui.Context, calls: *Controller) bool {
    if (!calls.is_full or !calls.isShown()) return false;
    if (c.shortcut(.{ .key = ui.Shortcut.escape })) {
        if (self.devices_at != null) self.devices_at = null else calls.is_full = false;
        c.changed = true;
    }
    // What is typed must not reach the composer behind.
    if (c.input.chars.len > 0 and c.input.chars[0] > ' ') c.input.chars = "";
    return true;
}

pub fn view(self: *CallView, c: *ui.Context, sys: design.System, calls: *Controller, choices: *CallSettings.Choices) void {
    const tk = sys.tokens;
    const call = &calls.call;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    ui.key(c, "call-view");
    const page = ui.div(c).fixed().sizeFull().column().bg(tk.surface_lowest).layer(layer).occlude();
    defer page.end();
    {
        const bar = ui.div(c).row().wFull().h(bar_h).px(12).itemsCenter().gap(8);
        defer bar.end();
        design.icon(c, if (call.video) .video else .phone, 16, tk.on_surface_variant);
        const names = ui.div(c).column().grow().minW(0);
        ui.text(c, design.clip(calls.title()), .{ .size = sys.size(.message), .weight = .semibold, .truncate = .ellipsis });
        status(c, sys, calls);
        names.end();
        if (design.iconButton(c, "call-minimize", .chevron_down, false, sys, sys.t("Back to the chat (Escape)"))) calls.is_full = false;
    }
    if (calls.notice) |text| {
        const line = ui.div(c).row().wFull().px(12).py(6).bg(tk.warning_container);
        ui.text(c, sys.tr(text), .{ .size = sys.size(.label), .color = tk.on_warning_container, .wrap = true });
        line.end();
    }
    const area: ui.Size = .{ .w = c.size.w - 24, .h = @max(80, c.size.h - bar_h - controls_h - 16 - @as(f32, if (calls.notice != null) 44 else 0)) };
    const stage = ui.div(c).wFull().grow().center().clip();
    pictures(c, sys, calls, area);
    stage.end();
    self.controls(c, sys, calls);
    if (self.devices_at) |at| {
        const pop = design.popover(c, sys, "call-devices", at, 300, 420);
        const inner = ui.div(c).column().wFull().p(12).gap(12);
        for (std.enums.values(@import("../calls/MediaEngine.zig").DeviceKind)) |kind| CallSettings.deviceList(c, sys, calls, choices, kind);
        inner.end();
        pop.end();
        if (pop.beside) {
            self.devices_at = null;
            c.changed = true;
        }
    }
}

/// How the call is doing. The time goes on only while it is drawn.
pub fn status(c: *ui.Context, sys: design.System, calls: *Controller) void {
    const call = &calls.call;
    const text: Text = switch (call.state) {
        .idle, .incoming_ringing => "",
        .preparing => sys.t("Starting the call…"),
        .outgoing_ringing => sys.t("Ringing…"),
        .connecting => sys.t("Connecting…"),
        .held => sys.t("On hold"),
        .reconnecting => sys.t("Reconnecting…"),
        .ended => sys.tr(endText(call.reason.?)),
        .active => time: {
            const ms = calls.nowMs() -| (call.started_ms orelse 0);
            c.frameIn(@as(f32, @floatFromInt(1000 - ms % 1000)) / 1000);
            var buffer: [16]u8 = undefined;
            break :time c.print("{s}", .{CallHistory.duration(&buffer, ms)});
        },
    };
    ui.text(c, text, .{ .size = sys.size(.label), .color = if (call.state == .ended) sys.tokens.warning else sys.tokens.on_surface_variant, .truncate = .ellipsis });
}

pub fn endText(reason: DirectCall.EndReason) Text {
    return switch (reason) {
        .local_hangup, .remote_hangup, .glare => i18n.mark("The call ended."),
        .rejected => i18n.mark("The call was declined."),
        .missed => i18n.mark("Missed call"),
        .invite_timeout => i18n.mark("Nobody answered."),
        .answered_elsewhere => i18n.mark("Answered on another device."),
        .media_failed => i18n.mark("The microphone or the media component failed."),
        .connection_failed => i18n.mark("The connection failed."),
        .encryption_unavailable => i18n.mark("The call could not be encrypted, so nothing was sent."),
    };
}

/// The picture of the other person, and the label that goes with it.
pub fn peerTile(calls: *const Controller, key: Text, size: ui.Size, is_small: bool) VideoTile.Options {
    const call = &calls.call;
    const camera = if (call.remote_camera_off) null else calls.find(.camera, false);
    return .{
        .key = key,
        .label = design.clip(calls.title()),
        .size = size,
        .track = camera,
        .initial = initialOf(calls.title()),
        .muted = call.remote_muted,
        .camera_off = call.video and call.isConnected() and camera == null,
        .is_small = is_small,
    };
}

fn pictures(c: *ui.Context, sys: design.System, calls: *Controller, area: ui.Size) void {
    const call = &calls.call;
    var main = peerTile(calls, "tile-main", area, false);
    const screen = if (call.remote_screen_off) null else calls.find(.screen, false);
    if (screen) |shared| {
        main.track = shared;
        main.is_screen = true;
        main.camera_off = false;
    }
    VideoTile.view(c, sys, main);
    const w = std.math.clamp(area.w * 0.24, 96, 220);
    const small: ui.Size = .{ .w = w, .h = w * 9 / 16 };
    // Over the free corner, with the peer beside the shared screen.
    const corner = ui.div(c).absolute().offset(@max(0, c.size.w - 24 - w), @max(8, area.h - 2 * small.h - 24)).column().h(2 * small.h + 8).justifyEnd().gap(8);
    defer corner.end();
    if (screen != null and calls.find(.camera, false) != null) VideoTile.view(c, sys, peerTile(calls, "tile-peer", small, true));
    if (call.sharing) {
        VideoTile.view(c, sys, .{ .key = "tile-share", .label = sys.t("Your screen"), .size = small, .track = calls.find(.screen, true), .initial = "", .is_screen = true, .is_small = true });
    }
    if (call.camera_on and call.isLive()) {
        VideoTile.view(c, sys, .{ .key = "tile-self", .label = sys.t("You"), .size = small, .track = calls.find(.camera, true), .initial = initialOf(call.own_user), .muted = call.muted, .is_small = true });
    }
}

const Look = struct { on: bool = false, danger: bool = false, enabled: bool = true };

fn control(c: *ui.Context, sys: design.System, key: Text, kind: design.Icon, word: Text, label: Text, look: Look) struct { clicked: bool, rect: ?ui.Rect } {
    const tk = sys.tokens;
    ui.key(c, key);
    const w = std.math.clamp((c.size.w - 16 - 5 * 4) / 6, 48, 76);
    var box = ui.div(c).column().w(w).py(4).gap(4).itemsCenter().rounded(sys.radius);
    box = if (look.enabled) box.hover(tk.surface_high).control() else box.opacity(0.45);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .selected = look.on, .enabled = look.enabled });
    const it = if (look.enabled) c.interact(box.index, .{ .focusable = true }) else null;
    const face = ui.div(c).size(40, 40).roundedFull().center().bg(if (look.danger) tk.error_fill else if (look.on) sys.theme.accent else tk.surface_highest);
    design.icon(c, kind, 18, if (look.danger) tk.on_error else if (look.on) sys.theme.accent_text else sys.theme.text);
    face.end();
    ui.text(c, word, .{ .size = sys.size(.caption), .weight = .medium, .truncate = .ellipsis });
    const hit = it orelse return .{ .clicked = false, .rect = null };
    if (hit.clicked) c.changed = true;
    return .{ .clicked = hit.clicked, .rect = hit.rect };
}

fn controls(self: *CallView, c: *ui.Context, sys: design.System, calls: *Controller) void {
    const call = &calls.call;
    const row = ui.div(c).row().wFull().h(controls_h).px(8).gap(4).center().bg(sys.tokens.surface_low);
    defer row.end();
    if (!call.isLive()) {
        if (ui.button(c, sys.t("Close"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) calls.dismiss();
        return;
    }
    const connected = call.isConnected();
    if (control(c, sys, "call-mute", if (call.muted) .microphone_off else .microphone, if (call.muted) sys.t("Unmute") else sys.t("Mute"), if (call.muted) sys.t("Turn the microphone on") else sys.t("Turn the microphone off"), .{ .on = call.muted }).clicked) calls.setMuted(!call.muted);
    if (control(c, sys, "call-camera", if (call.camera_on) .video else .video_off, if (call.camera_on) sys.t("Stop video") else sys.t("Video"), if (call.camera_on) sys.t("Turn the camera off") else sys.t("Turn the camera on"), .{ .on = call.camera_on }).clicked) calls.setCamera(!call.camera_on);
    if (control(c, sys, "call-share", .monitor, if (call.sharing) sys.t("Stop") else sys.t("Share"), if (call.sharing) sys.t("Stop sharing the screen") else sys.t("Share the screen"), .{ .on = call.sharing, .enabled = connected }).clicked) calls.setSharing(!call.sharing);
    if (control(c, sys, "call-hold", if (call.held) .play else .pause, if (call.held) sys.t("Resume") else sys.t("Hold"), if (call.held) sys.t("Resume the call") else sys.t("Hold the call"), .{ .on = call.held, .enabled = connected }).clicked) calls.setHeld(!call.held);
    const devices = control(c, sys, "call-devices-button", .speaker, sys.t("Devices"), sys.t("Choose devices"), .{ .on = self.devices_at != null });
    if (devices.clicked) self.devices_at = if (self.devices_at == null) devices.rect else null;
    if (control(c, sys, "call-end", .phone_off, sys.t("End"), sys.t("End the call"), .{ .danger = true }).clicked) calls.hangup();
}
