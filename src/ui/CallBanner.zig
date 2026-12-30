//! Someone calls. It shows over everything, also over dialogs, as it is gone within two minutes. The
//! system notification beside it says no more than the settings allow (`Notifications.ring`).
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Avatars = @import("Avatars.zig");
const Controller = @import("../calls/Controller.zig");
const initialOf = @import("../Workspace.zig").initial;

/// `joined` is the room, or the other account, whose call has to be left before this one can be accepted.
pub fn view(c: *ui.Context, sys: design.System, calls: *Controller, avatars: *Avatars, joined: ?[]const u8) void {
    if (!calls.call.isRinging()) return;
    const tk = sys.tokens;
    const call = &calls.call;
    const has_video = call.video;
    const kind = if (has_video) sys.t("Incoming video call") else sys.t("Incoming voice call");
    const title = design.clip(calls.title());
    const w = @min(400, c.size.w - 24);
    ui.key(c, "call-banner");
    const card = ui.div(c).fixed().offset((c.size.w - w) / 2, 12).w(w).layer(30).column().p(16).gap(14).rounded(design.radii.md)
        .bg(tk.surface_low).border(tk.outline_variant).borderW(1).shadowLg().occlude();
    defer card.end();
    ui.access.describe(c, card.index, .{ .role = .group, .label = c.print("{s}, {s}", .{ kind, title }), .expose_controls = true });
    {
        const top = ui.div(c).row().wFull().gap(12).itemsCenter();
        defer top.end();
        {
            const side = 48;
            const frame = ui.div(c).size(side, side);
            defer frame.end();
            const face = ui.div(c).size(side, side).roundedFull().bg(tk.surface_highest).center();
            if (!avatars.picture(c, face, calls.avatarUrl(), side, side / 2)) ui.text(c, initialOf(title), .{ .size = 18, .weight = .bold });
            face.end();
            const badge = ui.div(c).absolute().offset(side - 18, side - 18).size(20, 20).roundedFull().bg(tk.success).border(tk.surface_low).borderW(2).center();
            design.icon(c, if (has_video) .video else .phone, 10, tk.on_success);
            badge.end();
        }
        const words = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, title, .{ .size = sys.size(.title), .weight = .semibold, .truncate = .ellipsis });
        // A room can have any name, but nobody else has this ID.
        ui.text(c, design.clip(call.peer), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.text(c, kind, .{ .size = sys.size(.label), .weight = .medium, .color = tk.success, .truncate = .ellipsis });
        words.end();
        if (calls.ringtone.isAudible() and design.iconButton(c, "call-silence", .bell_off, false, sys, sys.t("Silence"))) {
            calls.ringtone.silence();
            c.changed = true;
        }
    }
    if (joined) |room| {
        const note = ui.div(c).row().wFull().px(10).py(8).rounded(sys.radius).bg(tk.warning_container);
        ui.text(c, sys.fmt(c, "Leave the call in {s} first.", .{design.clip(room)}), .{ .size = sys.size(.label), .color = tk.on_warning_container, .wrap = true });
        note.end();
    }
    const Choice = enum { decline, voice, video };
    var choice: ?Choice = null;
    // Three beside each other would cut their words.
    if (has_video and joined == null) {
        const first = ui.div(c).row().wFull();
        defer first.end();
        if (design.actionButton(c, sys, "call-accept-video", .video, sys.t("Accept video"), .{ .style = .primary, .grow = true })) choice = .video;
    }
    {
        const buttons = ui.div(c).row().wFull().gap(8);
        defer buttons.end();
        if (design.actionButton(c, sys, "call-decline", .phone_off, sys.t("Decline"), .{ .style = .danger, .grow = true })) choice = .decline;
        if (joined == null and design.actionButton(c, sys, "call-accept", .phone, if (has_video) sys.t("Audio only") else sys.t("Accept"), .{ .style = if (has_video) .secondary else .primary, .grow = true })) choice = .voice;
    }
    // After the last use of the call, which these end or change.
    switch (choice orelse return) {
        .decline => calls.hangup(),
        .voice => calls.accept(false),
        .video => calls.accept(true),
    }
}
