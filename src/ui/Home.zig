//! The start of the app: what waits for the user, what they keep at hand, and where to go next.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Workspace = @import("../Workspace.zig");
const Avatars = @import("Avatars.zig");
const ContextMenu = @import("ContextMenu.zig");
const Presence = @import("Presence.zig");
const Sections = @import("Sections.zig");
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
    /// Hashes of the IDs of the rooms that were open, the last one first.
    recent: []const u64 = &.{},
};

pub const Action = union(enum) {
    none,
    back,
    find,
    new_message,
    explore,
    create_room,
    create_space,
    /// A room or a Space, and its menu.
    open: Text,
    menu: Text,
};

/// More are in the list of rooms.
const max_waiting = 6;
const max_people = 8;
const max_recent = 6;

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
        ui.text(c, sys.t("Home"), .{ .size = sys.size(.message), .weight = .semibold });
    }
    design.hLine(c, tk.outline_variant);

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 16 else 28);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(1120).gap(26);
    defer inner.end();
    // Of the frame before. Another width makes another frame.
    c.node(inner.index).layout_dependent = true;
    const card_w: ?f32 = if (compact) null else cardWidth(if (c.rects.get(inner.id())) |rect| rect.w else 1120);
    welcome(c, sys, compact, data, &action);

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
            design.roomRow(c, sys, .{ .initial = Workspace.initial(room.title), .avatars = data.avatars, .url = room.avatar_url, .title = room.title, .subtitle = detail(c, sys, room), .unread = room.notification_count, .highlight = room.highlight_count, .encrypted = room.encrypted, .marked = room.marked_unread, .call = room.rtc });
            row.end();
            pick(c, row, room.id, data.is_live, &action);
            design.describeRoom(c, sys, row, room.encrypted, room.marked_unread, false, null, room.is_call);
        };
        if (waiting > max_waiting) ui.text(c, sys.fmt(c, "And {d} more, in the list of rooms", .{waiting - max_waiting}), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        if (waiting == 0) {
            const row = ui.div(c).row().wFull().px(14).py(12).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface_low);
            defer row.end();
            design.icon(c, if (data.has_failed) .warning else .check_circle, 16, if (data.has_failed) tk.warning else if (data.is_loading) tk.on_surface_variant else tk.success);
            ui.text(c, if (data.has_failed) sys.t("The rooms could not be loaded") else if (data.is_loading) sys.t("Loading rooms…") else sys.t("You're all caught up"), .{ .size = sys.size(.body) });
        }
    }

    roomCards(c, sys, card_w, data, .people, &action);
    roomCards(c, sys, card_w, data, .rooms, &action);

    {
        const sec = section(c, sys, sys.t("Favourites"));
        defer sec.end();
        const grid = ui.div(c).row().wFull().gap(10).wrapRows(10);
        defer grid.end();
        var count: usize = 0;
        for (data.spaces) |space| if (space.favourite) {
            count += 1;
            spaceCard(c, sys, card_w, space, data, &action);
        };
        for (data.rooms) |room| if (room.favourite) {
            count += 1;
            roomCard(c, sys, card_w, room, data, &action);
        };
        if (count == 0) ui.text(c, sys.t("Open the menu of a room and turn on Favourited to keep it here."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    }

    if (data.spaces.len > 0) {
        const sec = section(c, sys, sys.t("Spaces"));
        defer sec.end();
        const grid = ui.div(c).row().wFull().gap(10).wrapRows(10);
        defer grid.end();
        for (data.spaces) |space| if (space.top_level or space.favourite) spaceCard(c, sys, card_w, space, data, &action);
    }
    return action;
}

/// As many cards of at least 240 as fit beside each other, which end where the sections do.
fn cardWidth(width: f32) f32 {
    const columns = @max(1, @floor((width + 10) / (240 + 10)));
    return @floor((width - (columns - 1) * 10) / columns);
}

/// Who the user is, the way to any room, and what can be started.
fn welcome(c: *ui.Context, sys: design.System, compact: bool, data: Data, action: *Action) void {
    const tk = sys.tokens;
    const hero = ui.div(c).column().wFull().p(if (compact) 16 else 24).gap(16).rounded(sys.radius_md).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer hero.end();
    {
        const top = ui.div(c).row().wFull().gap(14).itemsCenter();
        defer top.end();
        const face = ui.div(c).size(52, 52).roundedFull().bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        data.avatars.view(c, face, data.user_id, Workspace.initial(data.user_id), 52, 26, 18);
        face.end();
        const words = ui.div(c).column().grow().minW(0).gap(3);
        defer words.end();
        const name = design.localpart(data.user_id);
        ui.text(c, if (name.len > 0) sys.fmt(c, "Hi, {s}", .{design.clip(name)}) else sys.t("Hi"), .{ .size = sys.size(.heading), .weight = .bold });
        ui.text(c, if (data.is_offline) sys.t("You are offline. This is what is stored on this device.") else sys.t("Pick up a conversation, or start a new one."), .{ .size = sys.size(.body), .color = if (data.is_offline) tk.warning else tk.on_surface_variant, .wrap = true });
    }
    {
        const find = ui.div(c).row().wFull().px(14).py(11).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1).hover(tk.surface_high).control();
        defer find.end();
        design.icon(c, .search, 16, tk.on_surface_variant);
        const prompt = ui.div(c).row().grow().minW(0);
        ui.text(c, sys.t("Go to a room or a person"), .{ .size = sys.size(.body), .color = tk.on_surface_variant, .truncate = .ellipsis });
        prompt.end();
        design.kbdTag(c, sys, sys.keys("K"));
        ui.access.describe(c, find.index, .{ .role = .button, .label = sys.t("Go to a room or a person") });
        if (c.interact(find.index, .{ .focusable = true }).clicked) action.* = .find;
    }
    if (!data.is_live) return;
    const cards = ui.div(c).row().wFull().gap(10).wrapRows(10);
    defer cards.end();
    for ([_]design.Icon{ .message_plus, .compass, .forum, .spaces }, [_]Text{ sys.t("Send a direct message"), sys.t("Explore public rooms"), sys.t("Create a room"), sys.t("New Space") }, [_]Action{ .new_message, .explore, .create_room, .create_space }, 0..) |kind, label, does, index| {
        const is_first = index == 0;
        ui.key(c, c.print("home-start:{t}", .{does}));
        const box = ui.div(c).column().w(140).grow().h(104).p(12).gap(10).itemsCenter().justifyCenter().rounded(sys.radius)
            .bg(if (is_first) sys.theme.accent else tk.surface).border(if (is_first) sys.theme.accent else tk.outline_variant).borderW(1).hover(if (is_first) sys.theme.accent_hover else tk.surface_high).control();
        defer box.end();
        design.icon(c, kind, 24, if (is_first) sys.theme.accent_text else sys.theme.text);
        ui.text(c, label, .{ .size = sys.size(.body), .weight = .semibold, .color = if (is_first) sys.theme.accent_text else sys.theme.text, .wrap = true, .max_lines = 2, .text_align = .center });
        ui.access.describe(c, box.index, .{ .role = .button, .label = label });
        if (c.interact(box.index, .{ .focusable = true }).clicked) action.* = does;
    }
}

/// The people that the user writes with, or their rooms: those that were just open come first.
// ponytail: the order is of this session, as the room list has no time of the last message.
fn roomCards(c: *ui.Context, sys: design.System, card_w: ?f32, data: Data, which: enum { people, rooms }, action: *Action) void {
    const max: usize = if (which == .people) max_people else max_recent;
    var some: std.ArrayList(Inbox.Room) = .empty;
    for (data.rooms) |room| if (Sections.isDirect(room) == (which == .people)) some.append(c.alloc(), room) catch return;
    if (some.items.len == 0) return;
    std.mem.sort(Inbox.Room, some.items, data.recent, struct {
        fn rank(recent: []const u64, room: Inbox.Room) usize {
            return std.mem.findScalar(u64, recent, std.hash.Wyhash.hash(0, room.id)) orelse recent.len;
        }
        fn isBefore(recent: []const u64, x: Inbox.Room, y: Inbox.Room) bool {
            return rank(recent, x) < rank(recent, y);
        }
    }.isBefore);
    const sec = section(c, sys, if (which == .people) sys.t("Direct messages") else sys.t("Recent rooms"));
    defer sec.end();
    const grid = ui.div(c).row().wFull().gap(10).wrapRows(10);
    defer grid.end();
    for (some.items[0..@min(max, some.items.len)]) |room| roomCard(c, sys, card_w, room, data, action);
}

fn roomCard(c: *ui.Context, sys: design.System, card_w: ?f32, room: Inbox.Room, data: Data, action: *Action) void {
    const other = Presence.partner(room);
    const presence = if (other) |id| if (data.avatars.worker) |worker| worker.presenceOf(id) else null else null;
    card(c, sys, card_w, .{
        .id = room.id,
        .title = room.title,
        .about = if (presence) |entry| Presence.words(c, sys, entry) else detail(c, sys, room),
        .unread = room.notification_count,
        .mentions = room.highlight_count,
        .marked = room.marked_unread,
        .avatar_url = room.avatar_url,
        .call = room.rtc,
        .is_call = room.is_call,
        .encrypted = room.encrypted,
        .is_person = other != null,
        .presence = if (presence) |entry| entry.presence else null,
    }, data, action);
}

fn spaceCard(c: *ui.Context, sys: design.System, card_w: ?f32, space: Inbox.Space, data: Data, action: *Action) void {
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
    card(c, sys, card_w, .{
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
    ui.text(c, title, .{ .size = sys.size(.message), .weight = .semibold });
    return box;
}

fn detail(c: *ui.Context, sys: design.System, room: Inbox.Room) Text {
    if (room.direct_user != null) return sys.t("Direct message");
    return switch (room.joined_member_count) {
        0 => sys.t("Room"),
        else => |count| sys.count(c, count, "1 member", "{d} members"),
    };
}

fn card(c: *ui.Context, sys: design.System, card_w: ?f32, of: struct { id: Text, title: Text, about: Text, unread: u64, mentions: u64, marked: bool, avatar_url: ?Text = null, call: ?RtcRoomBadge.RtcSummary = null, is_call: bool = false, is_person: bool = false, encrypted: bool = false, presence: ?Presence.State = null }, data: Data, action: *Action) void {
    const tk = sys.tokens;
    // A favourite is in two sections, which have a key each.
    ui.key(c, c.print("home-card:{s}", .{of.id}));
    var box = ui.div(c).row().p(12).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).hover(tk.surface_high).control();
    box = if (card_w) |w| box.w(w) else box.wFull();
    const radius: f32 = if (of.is_person) 17 else sys.radius;
    const mark = ui.div(c).size(34, 34).rounded(radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
    if (of.presence) |state| Presence.mark(c, sys, state, 34);
    if (!data.avatars.picture(c, mark, of.avatar_url, 34, radius)) ui.text(c, Workspace.initial(of.title), .{ .size = 13, .weight = .bold });
    mark.end();
    const col = ui.div(c).column().grow().gap(2);
    {
        const name = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer name.end();
        if (of.call != null) RtcRoomBadge.icon(c, .call_room, 13, tk.on_surface_variant);
        ui.text(c, design.clip(of.title), .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
    }
    ui.text(c, of.about, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
    col.end();
    if (of.call) |summary| RtcRoomBadge.pill(c, sys, summary);
    const count = if (of.mentions > 0) of.mentions else of.unread;
    if (count > 0) design.badge(c, sys, c.print("{s}{d}", .{ if (of.mentions > 0) "@" else "", count }), if (of.mentions > 0) tk.mention else tk.surface_highest, if (of.mentions > 0) tk.on_mention else sys.theme.text, null) else if (of.marked) design.unreadDot(c, sys);
    box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = c.print("{s}{s}{s}{s}", .{ design.clip(of.title), RtcRoomBadge.rowLabel(c, sys, of.call, of.is_call), if (of.marked) sys.t(", " ++ design.marked_label) else "", if (of.encrypted) sys.t(", Encrypted") else "" }) });
    pick(c, box, of.id, data.is_live, action);
}

fn pick(c: *ui.Context, box: ui.Div, id: Text, is_live: bool, action: *Action) void {
    if (c.interact(box.index, .{ .focusable = true }).clicked) action.* = .{ .open = id };
    if (is_live and ContextMenu.asked(c, box) != null) action.* = .{ .menu = id };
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
    // Once as waiting, and once among the rooms.
    try std.testing.expectEqual(4, seen);
}

test "the cards fill the width of the sections" {
    for ([_]f32{ 420, 700, 1008, 1120 }) |width| {
        const w = cardWidth(width);
        const columns = @floor((width + 10) / (w + 10));
        try std.testing.expect(w >= 200);
        try std.testing.expect(@abs(columns * (w + 10) - 10 - width) <= columns);
    }
}
