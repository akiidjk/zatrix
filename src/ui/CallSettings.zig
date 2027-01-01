//! The page of the settings for calls: devices, a preview that only runs when asked for, and what a call
//! starts with.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const i18n = @import("../i18n.zig");
const Controller = @import("../calls/Controller.zig");
const Devices = @import("../calls/Devices.zig");
const MediaEngine = @import("../calls/MediaEngine.zig");
const VideoTile = @import("VideoTile.zig");
const Kind = MediaEngine.DeviceKind;

/// Saved with the other settings.
pub const Choices = struct {
    microphone: Devices.Id = .{},
    speaker: Devices.Id = .{},
    camera: Devices.Id = .{},
    /// A video call starts without the own video.
    camera_off: bool = false,
    open_voice_view: bool = false,
    ringtone: bool = true,
    /// Hides the addresses of this device from the other side.
    relay_only: bool = false,

    pub fn device(self: *const Choices, kind: Kind) *const Devices.Id {
        return switch (kind) {
            inline else => |k| &@field(self, @tagName(k)),
        };
    }

    pub fn choose(self: *Choices, kind: Kind, id: []const u8) void {
        const next = Devices.Id.init(id) orelse return;
        switch (kind) {
            inline else => |k| @field(self, @tagName(k)) = next,
        }
    }
};

pub fn view(c: *ui.Context, sys: design.System, choices: *Choices, calls: ?*Controller) void {
    const tk = sys.tokens;
    const active = if (calls) |found| if (found.isAvailable() or found.is_elsewhere) found else null else null;
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, sys.t("Devices"), .{ .size = sys.size(.title), .weight = .semibold });
        if (active) |controller| {
            // Another account uses the devices, so nobody can look for them.
            if (!controller.is_elsewhere) {
                controller.findDevices();
                for (std.enums.values(Kind)) |kind| deviceList(c, sys, controller, choices, kind);
                ui.key(c, "refresh-devices");
                if (ui.button(c, sys.t("Refresh devices"), .{ .size = sys.size(.body), .focusable = true, .disabled = !controller.devices.is_known }).clicked) {
                    controller.refreshDevices();
                    c.changed = true;
                }
                design.hLine(c, tk.outline_variant);
            }
            preview(c, sys, controller);
        } else hint(c, sys, sys.t("Calls need the media component, which this build or system does not have. Your choices below stay saved."));
    }
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, sys.t("Calls"), .{ .size = sys.size(.title), .weight = .semibold });
        _ = design.toggle(c, sys, sys.t("Open voice rooms in call view instead of chat"), &choices.open_voice_view);
        _ = design.toggle(c, sys, sys.t("Start video calls with the camera off"), &choices.camera_off);
        _ = design.toggle(c, sys, sys.t("Ring for incoming calls"), &choices.ringtone);
        _ = design.toggle(c, sys, sys.t("Always use a relay"), &choices.relay_only);
        hint(c, sys, sys.t("A relay hides the network address of this device from the other person. Calls fail if your homeserver offers none."));
    }
}

fn hint(c: *ui.Context, sys: design.System, text: []const u8) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
}

pub fn kindLabel(kind: Kind) []const u8 {
    return switch (kind) {
        .microphone => i18n.mark("Microphone"),
        .speaker => i18n.mark("Speaker"),
        .camera => i18n.mark("Camera"),
    };
}

/// Also the quick switch of a call.
pub fn deviceList(c: *ui.Context, sys: design.System, calls: *Controller, choices: *Choices, kind: Kind) void {
    ui.key(c, @tagName(kind));
    const group = ui.div(c).column().wFull().gap(4);
    defer group.end();
    ui.text(c, sys.tr(kindLabel(kind)), .{ .size = sys.size(.body), .weight = .medium });
    if (!calls.devices.is_known) return hint(c, sys, sys.t("Looking for devices…"));
    if (!calls.devices.has(kind)) return hint(c, sys, sys.t("None is connected."));
    // Compared by value, as a click replaces what `choices` has.
    const chosen = choices.device(kind).*;
    const wanted = calls.devices.effective(kind, chosen.text());
    if (choice(c, sys, "", sys.t("System default"), wanted.len == 0)) choices.choose(kind, "");
    for (calls.devices.list) |device| {
        if (device.kind != kind) continue;
        if (choice(c, sys, device.id, design.clip(device.name), std.mem.eql(u8, device.id, wanted))) choices.choose(kind, device.id);
    }
    if (chosen.len > 0 and wanted.len == 0) hint(c, sys, sys.t("The device you chose is not connected."));
}

fn choice(c: *ui.Context, sys: design.System, key: []const u8, label: []const u8, on: bool) bool {
    ui.key(c, c.print("device:{s}", .{key}));
    const row = ui.div(c).row().wFull().px(8).py(5).gap(8).itemsCenter().rounded(sys.radius).hover(sys.tokens.surface_high).control();
    defer row.end();
    ui.access.describe(c, row.index, .{ .role = .radio_button, .label = label, .selected = on });
    const it = c.interact(row.index, .{ .focusable = true });
    ui.div(c).size(14, 14).roundedFull().border(if (on) sys.theme.accent else sys.tokens.outline).borderW(if (on) 5 else 1.5).end();
    ui.text(c, label, .{ .size = sys.size(.body), .truncate = .ellipsis });
    if (it.clicked) c.changed = true;
    return it.clicked and !on;
}

fn preview(c: *ui.Context, sys: design.System, calls: *Controller) void {
    if (calls.isBusy() or calls.is_elsewhere) return hint(c, sys, sys.t("The preview is not available during a call."));
    ui.key(c, "call-preview");
    if (ui.button(c, if (calls.is_previewing) sys.t("Stop preview") else sys.t("Test microphone and camera"), .{ .size = sys.size(.body), .focusable = true }).clicked) {
        calls.setPreview(!calls.is_previewing);
        c.changed = true;
    }
    if (calls.notice) |text| ui.text(c, sys.tr(text), .{ .size = sys.size(.label), .color = sys.tokens.warning, .wrap = true });
    if (!calls.is_previewing) return hint(c, sys, sys.t("The camera and the microphone stay off until you start the test. Nothing leaves this device."));
    const w = @min(320, c.size.w - 80);
    VideoTile.view(c, sys, .{ .key = "preview", .label = sys.t("Preview"), .size = .{ .w = w, .h = w * 9 / 16 }, .track = calls.find(.camera, true), .initial = "?", .camera_off = calls.find(.camera, true) == null });
    ui.text(c, sys.t("Microphone level"), .{ .size = sys.size(.label), .weight = .medium });
    const meter = ui.div(c).w(w).h(8).rounded(4).bg(sys.tokens.surface_highest).clip();
    ui.access.describe(c, meter.index, .{ .role = .progress_indicator, .label = sys.t("Microphone level"), .progress_percent = calls.level });
    ui.div(c).w(w * @as(f32, @floatFromInt(calls.level)) / 100).h(8).bg(sys.tokens.success).end();
    meter.end();
}
