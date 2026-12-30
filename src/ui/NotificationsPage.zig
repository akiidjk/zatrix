//! What waits for the user in all rooms: mentions, then other unread rooms, then invites. It names
//! rooms and counts as the room list does, and never shows what a message says.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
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
    avatars: *Avatars,
};

pub const Action = union(enum) { none, back, open: Text, answer: Invites.Choice, show_invite: Text };

pub fn view(c: *ui.Context, sys: design.System, data: Data) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();
    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (design.backButton(c, sys, "np-back", compact, sys.t("Back to timeline"))) action = .back;
        design.icon(c, .bell, 16, tk.on_surface_variant);
        ui.text(c, sys.t("Notifications"), .{ .size = sys.size(.message), .weight = .semibold, .truncate = .ellipsis });
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    var total = data.invites.len;
    for (data.rooms) |room| {
        if (room.isUnread()) total += 1;
    }

    if (total == 0) {
        const empty = ui.div(c).column().wFull().grow().p(24).center();
        defer empty.end();
        if (data.failed) {
            design.emptyState(c, sys, .warning, tk.warning, sys.t("The rooms could not be loaded"), null);
        } else if (data.loading) {
            design.emptyState(c, sys, null, null, null, sys.t("Loading rooms…"));
        } else {
            design.emptyState(c, sys, .check_circle, tk.on_surface_variant, sys.t("You're all caught up"), sys.t("New messages, mentions and invites show here."));
        }
        return action;
    }

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(720).gap(6);
    defer inner.end();

    for ([_]Text{ sys.t("Mentions"), sys.t("Unread") }, [_]bool{ true, false }) |heading, mentions| {
        var first = true;
        for (data.rooms) |room| {
            if ((room.highlight_count > 0) != mentions or (!mentions and !room.isUnread())) continue;
            if (first) ui.text(c, heading, .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            first = false;
            ui.key(c, c.print("np:{s}", .{room.id}));
            const row = ui.div(c).wFull().px(10).py(8).rounded(sys.radius).clip().bg(tk.surface_low).hover(tk.surface_high).control();
            design.roomRow(c, sys, .{ .initial = Workspace.initial(room.title), .avatars = data.avatars, .url = room.avatar_url, .title = room.title, .unread = room.notification_count, .highlight = room.highlight_count, .encrypted = room.encrypted, .marked = room.marked_unread, .call = room.rtc });
            const clicked = c.interact(row.index, .{ .focusable = true }).clicked;
            row.end();
            design.describeRoom(c, sys, row, room.encrypted, room.marked_unread, false, null, room.is_call);
            if (clicked) action = .{ .open = room.id };
        }
    }
    if (data.answers.view(c, sys, data.invites, data.avatars, .all)) |event| action = switch (event) {
        .answer => |choice| .{ .answer = choice },
        .show => |id| .{ .show_invite = id },
    };
    return action;
}
