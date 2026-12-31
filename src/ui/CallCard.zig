//! The one line of the timeline that a call has.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const CallHistory = @import("../client/CallHistory.zig");
const Text = []const u8;

/// True if the user wants to call back.
pub fn view(c: *ui.Context, sys: design.System, card: CallHistory.Card, user_id: Text, sender: Text, time: Text, can_call: bool) bool {
    const tk = sys.tokens;
    const is_bad = card.status == .missed or card.status == .failed;
    const color = if (is_bad) tk.warning else tk.on_surface_variant;
    ui.key(c, "call-card");
    const row = ui.div(c).row().wFull().gap(12);
    defer row.end();
    const mark = ui.div(c).row().w(if (sys.chat.avatars) 34 else 16).pt(2).justifyCenter();
    design.icon(c, if (card.video) .video else if (is_bad) .phone_off else .phone, 16, color);
    mark.end();
    const block = ui.div(c).row().w(0).grow().gap(8).itemsCenter().wrapRows(4);
    defer block.end();
    @import("Avatars.zig").mark(c, sys, user_id, sender, 18);
    ui.text(c, sender, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
    const line_text: Text = if (card.duration_ms) |ms| blk: {
        var buffer: [16]u8 = undefined;
        break :blk c.print("{s}: {s}, {s}", .{ sys.tr(card.title()), sys.tr(card.text()), CallHistory.duration(&buffer, ms) });
    } else c.print("{s}: {s}", .{ sys.tr(card.title()), sys.tr(card.text()) });
    ui.text(c, line_text, .{ .size = sys.size(.body), .color = color });
    ui.text(c, time, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    return can_call and !card.is_outgoing and card.status == .missed and design.textLink(c, sys, sys.t("Call back"), .label);
}
