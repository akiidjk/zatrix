//! What stands before a call: who is there, which devices to use, and whether it is possible at all. Until
//! Join, nobody learns that the user is here.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const contracts = @import("../calls/RtcContracts.zig");
const badge = @import("RtcRoomBadge.zig");
const Pictures = @import("RtcGrid.zig").Pictures;
const RtcSession = @import("../calls/RtcSession.zig");
const RtcLobby = @This();
const MediaEngine = contracts.MediaEngine;
const Text = []const u8;

const max_names = 8;

/// The list of devices that is open.
picker: ?MediaEngine.DeviceKind = null,

/// True once the user cancels, and wants to see something else.
pub fn view(self: *RtcLobby, c: *ui.Context, sys: design.System, session: *RtcSession, pictures: *Pictures, now_ms: u64) bool {
    const room = session.room orelse return true;
    const tk = sys.tokens;
    const busy = session.isActive() or session.machine.state == .leaving;
    ui.key(c, "rtc-lobby");
    const page = ui.div(c).column().wFull().grow().scrollY().itemsCenter().p(16);
    defer page.end();
    const panel = ui.div(c).column().wFull().maxW(560).gap(14);
    defer panel.end();
    {
        const title = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer title.end();
        ui.access.describe(c, title.index, .{ .role = .static_text, .label = room.name, .header = true, .level = 2 });
        badge.icon(c, .call_room, 20, tk.on_surface_variant);
        const words = ui.div(c).column().grow().minW(0);
        ui.text(c, room.name, .{ .size = sys.size(.heading), .weight = .semibold, .truncate = .ellipsis });
        words.end();
    }
    const refusal = session.refusal();
    if (refusal) |words| {
        note(c, sys, "rtc-refusal", if (room.encryption == .none) .warning else .lock, sys.tr(words), .danger);
    } else {
        if (session.machine.reason) |reason| note(c, sys, "rtc-failure", .warning, sys.tr(reason.text()), .danger);
        note(c, sys, "rtc-security", .shield, sys.t("Not end-to-end encrypted. The connection to the call server is encrypted, but that server can hear and see the call."), .warning);
    }
    if (session.notice) |notice| note(c, sys, "rtc-notice", .warning, sys.tr(notice.text()), .warning);
    viewPeople(c, sys, session);
    if (refusal == null and !busy) {
        self.viewPreview(c, sys, session, pictures);
        // `toggle` writes, and the session has to hear of it.
        var microphone = session.microphone;
        if (design.toggle(c, sys, sys.t("Join with the microphone on"), &microphone)) session.setMicrophone(microphone);
        var camera = session.camera;
        if (design.toggle(c, sys, sys.t("Join with the camera on"), &camera)) session.setCamera(camera);
        self.viewDevices(c, sys, session);
    }
    const buttons = ui.div(c).row().wFull().itemsCenter().justifyEnd().gap(8);
    defer buttons.end();
    const cancelled = session.machine.state != .leaving and ui.button(c, sys.t("Cancel"), .{ .focusable = true }).clicked;
    if (cancelled) session.cancel(now_ms);
    const label: Text = switch (session.machine.state) {
        .leaving => sys.t("Leaving…"),
        .discovering, .authorizing, .joining => sys.t("Joining…"),
        .failed => sys.t("Try again"),
        else => sys.t("Join"),
    };
    if (ui.button(c, label, .{ .variant = .primary, .disabled = refusal != null or busy, .focusable = true }).clicked) session.join(now_ms);
    return cancelled;
}

/// Words that need more than one line on a small window.
pub fn note(c: *ui.Context, sys: design.System, key: Text, icon: design.Icon, words: Text, tone: design.Tone) void {
    const colors = design.toneColors(sys, tone);
    ui.key(c, key);
    const box = ui.div(c).row().wFull().itemsStart().gap(8).px(12).py(9).rounded(sys.radius).bg(colors.bg).border(colors.border).borderW(1);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .static_text, .label = words });
    design.icon(c, icon, 15, colors.fg);
    const column = ui.div(c).column().grow().minW(0);
    defer column.end();
    ui.text(c, words, .{ .size = sys.size(.label), .color = colors.fg, .wrap = true });
}

fn viewPeople(c: *ui.Context, sys: design.System, session: *RtcSession) void {
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    const summary = session.roster.summary();
    ui.text(c, badge.countText(c, sys, summary) orelse sys.t("Who is in the call is not known yet"), .{ .size = sys.size(.body), .weight = .medium, .wrap = true });
    const list = ui.div(c).row().wFull().gap(6).wrapRows(6);
    defer list.end();
    ui.access.describe(c, list.index, .{ .role = .list, .label = sys.t("People in the call") });
    const present = session.roster.present(c.alloc()) catch return;
    var shown: usize = 0;
    next: for (present, 0..) |member, index| {
        for (present[0..index]) |other| if (std.mem.eql(u8, other.sender, member.sender)) continue :next;
        if (shown == max_names) {
            ui.text(c, sys.fmt(c, "and {d} more", .{summary.participant_count.? - shown}), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
            break;
        }
        shown += 1;
        const name = design.personName(c, sys.people.members, member.sender);
        const pill = ui.div(c).row().itemsCenter().gap(6).maxW(200).px(8).py(4).rounded(sys.radius_sm).bg(sys.tokens.surface_high);
        defer pill.end();
        ui.access.describe(c, pill.index, .{ .role = .static_text, .label = name });
        @import("Avatars.zig").mark(c, sys, member.sender, name, 18);
        ui.text(c, name, .{ .size = sys.size(.label), .truncate = .ellipsis });
    }
}

fn viewPreview(_: *RtcLobby, c: *ui.Context, sys: design.System, session: *RtcSession, pictures: *Pictures) void {
    var shown = session.preview;
    if (design.toggle(c, sys, sys.t("Show what my camera sees (only to me)"), &shown)) session.setPreview(shown);
    if (!session.preview) return;
    ui.key(c, "rtc-preview");
    const box = ui.div(c).wFull().h(200).rounded(sys.radius_md).bg(sys.tokens.surface_lowest).clip().center();
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .image, .label = sys.t("Preview of your camera") });
    const area = c.rects.get(box.id()) orelse ui.Rect{ .x = 0, .y = 0, .w = 200, .h = 200 };
    if (session.preview_track) |track| if (pictures.draw(c, session.engine.?, track, .{ .w = area.w, .h = area.h })) return;
    ui.text(c, sys.t("Starting the camera…"), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
}

/// One row for each kind of device. A click opens the others under it.
pub fn viewDevices(self: *RtcLobby, c: *ui.Context, sys: design.System, session: *RtcSession) void {
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    for ([_]MediaEngine.DeviceKind{ .microphone, .camera, .speaker }) |kind| {
        const title: Text = switch (kind) {
            .microphone => sys.t("Microphone"),
            .camera => sys.t("Camera"),
            .speaker => sys.t("Speaker"),
        };
        const current = session.selectedDevice(kind);
        const is_open = self.picker == kind;
        const words = if (current) |device| device.name else sys.t("None found");
        if (deviceRow(c, sys, c.print("rtc-device:{t}", .{kind}), c.print("{s}: {s}", .{ title, words }), .{ .button = is_open }) and current != null) self.picker = if (is_open) null else kind;
        if (!is_open) continue;
        const list = ui.div(c).column().wFull().pl(12).gap(4);
        defer list.end();
        for (session.devices.items, 0..) |device, index| {
            if (device.kind != kind) continue;
            const chosen = std.mem.eql(u8, device.id, current.?.id);
            if (!deviceRow(c, sys, c.print("rtc-device:{t}:{d}", .{ kind, index }), device.name, .{ .choice = chosen })) continue;
            session.selectDevice(kind, device.id);
            self.picker = null;
        }
    }
}

fn deviceRow(c: *ui.Context, sys: design.System, key: Text, label: Text, look: union(enum) { button: bool, choice: bool }) bool {
    ui.key(c, key);
    const row = ui.div(c).row().wFull().itemsCenter().gap(8).px(10).py(8).rounded(sys.radius).bg(sys.tokens.surface_low).border(sys.tokens.outline_variant).borderW(1).hover(sys.tokens.surface_high).control();
    defer row.end();
    ui.access.describe(c, row.index, .{ .role = .button, .label = label, .selected = look == .choice and look.choice });
    const words = ui.div(c).column().grow().minW(0);
    ui.text(c, label, .{ .size = sys.size(.body), .truncate = .ellipsis });
    words.end();
    switch (look) {
        .button => |is_open| design.icon(c, if (is_open) .chevron_up else .chevron_down, 14, sys.tokens.on_surface_variant),
        .choice => |chosen| if (chosen) design.icon(c, .check_circle, 14, sys.tokens.on_surface_variant),
    }
    return c.interact(row.index, .{ .focusable = true }).clicked;
}
