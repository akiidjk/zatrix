//! The one line of the timeline that a call has.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const CallHistory = @import("../client/CallHistory.zig");
const Text = []const u8;

/// True if the user wants to call back.
pub fn view(c: *ui.Context, sys: design.System, card: CallHistory.Card, sender: Text, time: Text, can_call: bool) bool {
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
    ui.text(c, design.clip(sender), .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
    ui.text(c, card.line(c.alloc()) catch card.title(), .{ .size = sys.scaleFont(13), .color = color });
    ui.text(c, time, .{ .size = 11, .color = tk.on_surface_variant });
    return can_call and !card.is_outgoing and card.status == .missed and design.textLink(c, "Call back", 12);
}
