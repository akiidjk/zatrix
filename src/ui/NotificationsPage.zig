//! What waits for the user in all rooms: mentions, then other unread rooms, then invites. It names
//! rooms and counts as the room list does, and never shows what a message says.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Invites = @import("Invites.zig");
const Workspace = @import("../Workspace.zig");
const Text = []const u8;

pub const Data = struct {
    rooms: []const Inbox.Room,
    invites: []const Inbox.Invite,
    answers: *Invites,
    /// No room is known yet, so nothing says that the user is up to date.
    loading: bool,
    /// The storage gives no rooms.
    failed: bool,
};

pub const Action = union(enum) { none, back, open: Text, answer: Invites.Choice };

pub fn view(c: *ui.Context, sys: design.System, data: Data) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();
    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (compact and design.iconButton(c, "np-back", .chevron_left, false, sys, "Back")) action = .back;
        design.icon(c, .bell, 16, tk.on_surface_variant);
        ui.text(c, "Notifications", .{ .size = sys.scaleFont(14), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        if (!compact and ui.button(c, "Back to timeline", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) action = .back;
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(720).gap(6);
    defer inner.end();

    var shown = data.invites.len;
    for ([_]Text{ "Mentions", "Unread" }, [_]bool{ true, false }) |heading, mentions| {
        var first = true;
        for (data.rooms) |room| {
            if ((room.highlight_count > 0) != mentions or (!mentions and room.notification_count == 0)) continue;
            if (first) ui.text(c, heading, .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            first = false;
            shown += 1;
            ui.key(c, c.print("np:{s}", .{room.id}));
            const row = ui.div(c).wFull().px(10).py(8).rounded(sys.radius).clip().bg(tk.surface_low).hover(tk.surface_high).control();
            design.roomRow(c, sys, Workspace.initial(room.title), room.title, null, null, room.notification_count, room.highlight_count, room.encrypted, false, false, false);
            const clicked = c.interact(row.index, .{ .focusable = true }).clicked;
            row.end();
            if (room.encrypted) design.describeEncrypted(c, row);
            if (clicked) action = .{ .open = room.id };
        }
    }
    if (data.answers.view(c, sys, data.invites)) |choice| action = .{ .answer = choice };

    if (shown == 0) {
        const empty = ui.div(c).column().wFull().p(24).itemsCenter().gap(8);
        defer empty.end();
        if (data.failed) {
            design.icon(c, .warning, 22, tk.warning);
            ui.text(c, "The rooms could not be loaded", .{ .size = sys.scaleFont(14), .weight = .semibold });
        } else if (data.loading) {
            ui.text(c, "Loading rooms…", .{ .size = 12, .color = tk.on_surface_variant });
        } else {
            design.icon(c, .check_circle, 22, tk.on_surface_variant);
            ui.text(c, "You're all caught up", .{ .size = sys.scaleFont(14), .weight = .semibold });
            ui.text(c, "New messages, mentions and invites show here.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
        }
    }
    return action;
}
