//! Someone calls. It shows over everything, also over dialogs, as it is gone within two minutes. The
//! system notification beside it says no more than the settings allow (`Notifications.ring`).
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Controller = @import("../calls/Controller.zig");

/// `joined` is the room, or the other account, whose call has to be left before this one can be accepted.
pub fn view(c: *ui.Context, sys: design.System, calls: *Controller, joined: ?[]const u8) void {
    if (!calls.call.isRinging()) return;
    const tk = sys.tokens;
    const call = &calls.call;
    const kind = if (call.video) sys.t("Incoming video call") else sys.t("Incoming voice call");
    const w = @min(440, c.size.w - 16);
    ui.key(c, "call-banner");
    const card = ui.div(c).fixed().offset((c.size.w - w) / 2, 8).w(w).layer(30).column().p(14).gap(12).rounded(design.radii.md)
        .bg(tk.surface_low).border(sys.theme.accent).borderW(2).shadowLg().occlude();
    defer card.end();
    ui.access.describe(c, card.index, .{ .role = .group, .label = c.print("{s}, {s}", .{ kind, design.clip(calls.title()) }), .expose_controls = true });
    {
        const top = ui.div(c).row().wFull().gap(12).itemsCenter();
        defer top.end();
        const mark = ui.div(c).size(36, 36).roundedFull().bg(tk.surface_highest).center();
        design.icon(c, if (call.video) .video else .phone, 18, sys.theme.text);
        mark.end();
        const words = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, design.clip(calls.title()), .{ .size = 14, .weight = .semibold, .truncate = .ellipsis });
        // A room can have any name, but nobody else has this ID.
        ui.text(c, design.clip(call.peer), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.text(c, kind, .{ .size = 12, .color = tk.on_surface_variant });
        words.end();
    }
    if (joined) |room| ui.text(c, sys.fmt(c, "Leave the call in {s} first.", .{design.clip(room)}), .{ .size = 12, .color = tk.warning, .wrap = true });
    const buttons = ui.div(c).row().wFull().gap(8).wrapRows(8);
    defer buttons.end();
    if (joined == null and ui.button(c, sys.t("Accept audio"), .{ .variant = .primary, .size = 13, .focusable = true }).clicked) calls.accept(false);
    if (joined == null and call.isRinging() and ui.button(c, sys.t("Accept video"), .{ .variant = if (call.video) .primary else .secondary, .size = 13, .focusable = true }).clicked) calls.accept(true);
    if (call.isRinging() and ui.button(c, sys.t("Decline"), .{ .variant = .danger, .size = 13, .focusable = true }).clicked) calls.hangup();
    if (calls.ringtone.isAudible() and ui.button(c, sys.t("Silence"), .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) {
        calls.ringtone.silence();
        c.changed = true;
    }
}
