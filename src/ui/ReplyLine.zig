//! The message that another one answers, on a line over it: a hook from the avatar below, who wrote it
//! and how it starts.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const MessageText = @import("MessageText.zig");
const Workspace = @import("../Workspace.zig");

/// `avatar` is the width of the one below, and `gap` what is between that and the text. True when it was
/// pressed, to go to the message.
pub fn view(c: *ui.Context, sys: design.System, members: []const Inbox.RoomMember, avatars: ?*Avatars, reply: Inbox.ReplyPreview, avatar: f32, gap: f32) bool {
    const tk = sys.tokens;
    ui.key(c, "reply-line");
    const line = ui.div(c).row().wFull().h(20).itemsCenter();
    defer line.end();
    if (sys.chat.avatars) {
        // Only one corner of the box is in view, which is the hook.
        const hook = ui.div(c).w(avatar + gap).hFull().row().justifyEnd().itemsEnd();
        defer hook.end();
        const view_w = avatar / 2 + gap - 4;
        const corner = ui.div(c).size(view_w, 11).clip();
        defer corner.end();
        ui.div(c).absolute().offset(0, 0).size(view_w * 2, 30).rounded(6).border(tk.outline).borderW(2).end();
    }
    const name = if (reply.sender) |sender| design.personName(c, members, sender) else sys.t("Reply");
    const body = reply.body orelse sys.t("Earlier message");
    const target = ui.div(c).row().grow().w(0).minW(0).hFull().gap(5).itemsCenter().rounded(sys.radius_sm).control();
    if (sys.chat.avatars) if (reply.sender) |sender| {
        const picture = ui.div(c).size(16, 16).roundedFull().bg(tk.surface_high).center().clip();
        defer picture.end();
        ui.access.hide(c, picture.index);
        if (avatars) |all| all.view(c, picture, sender, Workspace.initial(name), 16, 8, 8) else ui.text(c, Workspace.initial(name), .{ .size = 8, .weight = .bold });
    };
    const who = ui.div(c).row().maxW(180);
    ui.text(c, name, .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
    who.end();
    const text = ui.div(c).row().w(0).grow().minW(0).clip();
    MessageText.plainText(c, sys, design.clip(body), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
    text.end();
    target.end();
    ui.access.describe(c, target.index, .{ .role = .button, .label = sys.fmt(c, "Answer to {s}: {s}", .{ name, design.clip(body) }) });
    return c.interact(target.index, .{ .focusable = true }).clicked;
}
