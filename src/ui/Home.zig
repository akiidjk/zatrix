//! The start of the app: what waits for the user, what they keep at hand, and where to go next.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Workspace = @import("../Workspace.zig");
const Avatars = @import("Avatars.zig");
const RtcRoomBadge = @import("RtcRoomBadge.zig");
const Text = []const u8;

pub const Data = struct {
    user_id: Text,
    rooms: []const Inbox.Room,
    spaces: []const Inbox.Space,
    /// There is a server, so rooms can be added and changed.
    is_live: bool,
    is_offline: bool,
    /// No room is known yet, so nothing says that the user is up to date.
    is_loading: bool,
    /// The storage gave no rooms.
    has_failed: bool,
    /// The room behind this page.
    active: ?Text,
    avatars: *Avatars,
};

pub const Action = union(enum) {
    none,
    back,
    find,
    new_message,
    /// Open the menu of what can be created or joined.
    create,
    /// A room or a Space, and its menu.
    open: Text,
    menu: Text,
};

/// More are in the list of rooms.
const max_waiting = 6;

pub fn view(c: *ui.Context, sys: design.System, data: Data) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();
    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        defer hdr.end();
        if (compact) {
            if (design.backButton(c, sys, "home-back", true, sys.t("Back"))) action = .back;
        } else if (data.active) |title| {
            if (design.backButton(c, sys, "home-back", false, sys.fmt(c, "Back to {s}", .{design.clip(title)}))) action = .back;
        }
        design.icon(c, .home, 16, tk.on_surface_variant);
        ui.text(c, sys.t("Home"), .{ .size = sys.scaleFont(14), .weight = .semibold });
    }
    design.hLine(c, tk.outline_variant);

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 16 else 28);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(860).gap(26);
    defer inner.end();

    {
        const top = ui.div(c).column().wFull().gap(14);
        defer top.end();
        const name = data.user_id[@intFromBool(data.user_id.len > 0 and data.user_id[0] == '@') .. std.mem.findScalar(u8, data.user_id, ':') orelse data.user_id.len];
        ui.text(c, if (name.len > 0) sys.fmt(c, "Hi, {s}", .{design.clip(name)}) else sys.t("Hi"), .{ .size = sys.scaleFont(24), .weight = .bold });
        if (data.is_offline) ui.text(c, sys.t("You are offline. This is what is stored on this device."), .{ .size = 12, .color = tk.warning, .wrap = true });
        const find = ui.div(c).row().wFull().px(14).py(11).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).hover(tk.surface_high).control();
        design.icon(c, .search, 16, tk.on_surface_variant);
        ui.text(c, sys.t("Go to a room or a person"), .{ .size = 13, .color = tk.on_surface_variant });
        ui.spacer(c);
        design.kbdTag(c, sys, sys.keys("K"));
        find.end();
        ui.access.describe(c, find.index, .{ .role = .button, .label = sys.t("Go to a room or a person") });
        if (c.interact(find.index, .{ .focusable = true }).clicked) action = .find;
        if (data.is_live) {
            const row = ui.div(c).row().wFull().gap(8).wrapRows(8);
            defer row.end();
            if (ui.button(c, sys.t("New message"), .{ .variant = .primary, .size = 12, .focusable = true }).clicked) action = .new_message;
            if (ui.button(c, sys.t("Create or join"), .{ .variant = .secondary, .size = 12, .focusable = true }).clicked) action = .create;
        }
    }

    {
        const sec = section(c, sys, sys.t("Waiting for you"));
        defer sec.end();
        var waiting: usize = 0;
        // Those that name the user come first.
        for ([_]bool{ true, false }) |mentions| for (data.rooms) |room| {
            if ((room.highlight_count > 0) != mentions or !mentions and !room.isUnread()) continue;
            waiting += 1;
            if (waiting > max_waiting) continue;
            ui.key(c, c.print("home-new:{s}", .{room.id}));
            const row = ui.div(c).wFull().px(10).py(8).rounded(sys.radius).clip().bg(tk.surface_low).hover(tk.surface_high).control();
            design.roomRow(c, sys, Workspace.initial(room.title), data.avatars, room.avatar_url, room.title, detail(c, sys, room), null, room.notification_count, room.highlight_count, room.encrypted, false, false, false, room.marked_unread, null, room.rtc);
            row.end();
            pick(c, row, room.id, data.is_live, &action);
            design.describeRoom(c, sys, row, room.encrypted, room.marked_unread, false, null, room.is_call);
        };
        if (waiting > max_waiting) ui.text(c, sys.fmt(c, "And {d} more, in the list of rooms", .{waiting - max_waiting}), .{ .size = 12, .color = tk.on_surface_variant });
        if (waiting == 0) {
            const row = ui.div(c).row().wFull().px(14).py(12).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface_low);
            defer row.end();
            design.icon(c, if (data.has_failed) .warning else .check_circle, 16, if (data.has_failed) tk.warning else if (data.is_loading) tk.on_surface_variant else tk.success);
            ui.text(c, if (data.has_failed) sys.t("The rooms could not be loaded") else if (data.is_loading) sys.t("Loading rooms…") else sys.t("You're all caught up"), .{ .size = 13 });
        }
    }

    {
        const sec = section(c, sys, sys.t("Favourites"));
        defer sec.end();
        const grid = ui.div(c).row().wFull().gap(10).wrapRows(10);
        defer grid.end();
        var count: usize = 0;
        for (data.spaces) |space| if (space.favourite) {
            count += 1;
            spaceCard(c, sys, compact, space, data, &action);
        };
        for (data.rooms) |room| if (room.favourite) {
            count += 1;
            card(c, sys, compact, .{
                .id = room.id,
                .title = room.title,
                .about = detail(c, sys, room),
                .unread = room.notification_count,
                .mentions = room.highlight_count,
                .marked = room.marked_unread,
                .avatar_url = room.avatar_url,
                .call = room.rtc,
                .is_call = room.is_call,
            }, data, &action);
        };
        if (count == 0) ui.text(c, sys.t("Right-click a room and choose Add to favourites to keep it here."), .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    }

    if (data.spaces.len > 0) {
        const sec = section(c, sys, sys.t("Spaces"));
        defer sec.end();
        const grid = ui.div(c).row().wFull().gap(10).wrapRows(10);
        defer grid.end();
        for (data.spaces) |space| if (space.top_level or space.favourite) spaceCard(c, sys, compact, space, data, &action);
    }
    return action;
}

fn spaceCard(c: *ui.Context, sys: design.System, compact: bool, space: Inbox.Space, data: Data, action: *Action) void {
    var joined: usize = 0;
    var unread: u64 = 0;
    var mentions: u64 = 0;
    var marked = false;
    for (data.rooms) |room| if (space.contains(room.id)) {
        joined += 1;
        unread += room.notification_count;
        mentions += room.highlight_count;
        marked = marked or room.marked_unread;
    };
    card(c, sys, compact, .{
        .id = space.id,
        .title = space.title,
        .about = if (joined == 1) sys.t("1 room of yours") else sys.fmt(c, "{d} rooms of yours", .{joined}),
        .unread = unread,
        .mentions = mentions,
        .marked = marked,
        .avatar_url = space.avatar_url,
    }, data, action);
}

fn section(c: *ui.Context, sys: design.System, title: Text) ui.Div {
    ui.key(c, title);
    const box = ui.div(c).column().wFull().gap(8);
    ui.text(c, title, .{ .size = sys.scaleFont(14), .weight = .semibold });
    return box;
}

fn detail(c: *ui.Context, sys: design.System, room: Inbox.Room) Text {
    if (room.direct_user != null) return sys.t("Direct message");
    return switch (room.joined_member_count) {
        0 => sys.t("Room"),
        else => |count| sys.count(c, count, "1 member", "{d} members"),
    };
}

fn card(c: *ui.Context, sys: design.System, compact: bool, of: struct { id: Text, title: Text, about: Text, unread: u64, mentions: u64, marked: bool, avatar_url: ?Text = null, call: ?RtcRoomBadge.RtcSummary = null, is_call: bool = false }, data: Data, action: *Action) void {
    const tk = sys.tokens;
    ui.key(c, c.print("home-card:{s}", .{of.id}));
    var box = ui.div(c).row().p(12).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).hover(tk.surface_high).control();
    box = if (compact) box.wFull() else box.w(260);
    const mark = ui.div(c).size(34, 34).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
    if (!data.avatars.picture(c, mark, of.avatar_url, 34, sys.radius)) ui.text(c, Workspace.initial(of.title), .{ .size = 13, .weight = .bold });
    mark.end();
    const col = ui.div(c).column().grow().gap(2);
    {
        const name = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer name.end();
        if (of.call != null) RtcRoomBadge.icon(c, .call_room, 13, tk.on_surface_variant);
        ui.text(c, design.clip(of.title), .{ .size = 13, .weight = .semibold, .truncate = .ellipsis });
    }
    ui.text(c, of.about, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
    col.end();
    if (of.call) |summary| RtcRoomBadge.pill(c, sys, summary);
    const count = if (of.mentions > 0) of.mentions else of.unread;
    if (count > 0) design.badge(c, c.print("{s}{d}", .{ if (of.mentions > 0) "@" else "", count }), if (of.mentions > 0) tk.mention else tk.surface_highest, if (of.mentions > 0) tk.on_mention else sys.theme.text, null) else if (of.marked) design.unreadDot(c, sys);
    box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = c.print("{s}{s}{s}", .{ design.clip(of.title), RtcRoomBadge.rowLabel(c, sys, of.call, of.is_call), if (of.marked) sys.t(", " ++ design.marked_label) else "" }) });
    pick(c, box, of.id, data.is_live, action);
}

fn pick(c: *ui.Context, box: ui.Div, id: Text, is_live: bool, action: *Action) void {
    const it = c.interact(box.index, .{ .focusable = true });
    if (it.clicked) action.* = .{ .open = id };
    if (it.secondary_clicked and is_live) action.* = .{ .menu = id };
}

test "a screen reader is told that a room that waits is encrypted" {
    const Page = struct {
        avatars: Avatars = .{},

        fn draw(self: *@This(), c: *ui.Context) void {
            _ = view(c, design.presets[0], .{
                .user_id = "@alice:matrix.test",
                .rooms = &.{
                    .{ .id = "!a:matrix.test", .title = "Aardvark", .encrypted = true, .notification_count = 1 },
                    .{ .id = "!z:matrix.test", .title = "Zebra", .notification_count = 1 },
                },
                .spaces = &.{},
                .is_live = true,
                .is_offline = false,
                .is_loading = false,
                .has_failed = false,
                .active = null,
                .avatars = &self.avatars,
            });
        }
    };
    var page: Page = .{};
    defer page.avatars.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&page, Page.draw), .{ .width = 900, .height = 700 });
    defer tester.deinit();
    tester.settle(0.2);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var all: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&tester.ctx, arena.allocator(), &all);
    var seen: usize = 0;
    for (all.items) |element| for ([_]Text{ "Aardvark", "Zebra" }, [_]bool{ true, false }) |title, encrypted| {
        if (element.role != .button or std.mem.find(u8, element.label, title) == null) continue;
        seen += 1;
        try std.testing.expectEqual(encrypted, std.mem.endsWith(u8, element.label, ", Encrypted"));
    };
    try std.testing.expectEqual(2, seen);
}
