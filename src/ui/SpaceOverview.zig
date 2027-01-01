//! The Spaces and directory screen. Home searches the published room list and shows what was joined,
//! and a selected Space lists what is below it. Names, topics and aliases are server text of strangers:
//! they are only drawn as text, cut to a bounded single line.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const matrix = @import("matrix");
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const ContextMenu = @import("ContextMenu.zig");
const Create = @import("Create.zig");
const Avatars = @import("Avatars.zig");
const Rtc = @import("../calls/RtcIntegration.zig");
const RtcRoomBadge = Rtc.RtcRoomBadge;
const SpaceOverview = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;
const Children = Inbox.SpaceChildren;
const Request = Inbox.Action.Request;
const Room = Inbox.Action.DirectoryRoom;

/// The Space of `--preview`.
pub const sample_directory = [_]Room{
    .{ .id = "design", .name = "Zatrix design", .alias = "#design-review:zatrix.dev", .topic = "How Zatrix looks and works", .members = 29, .join_rule = .invite },
    .{ .id = "dev", .name = "Engineering", .alias = "#engineering:zatrix.dev", .topic = "Work on the client", .members = 14, .join_rule = .invite, .encrypted = true },
    .{ .id = "general", .name = "General", .alias = "#general:zatrix.dev", .topic = "Everything else", .members = 48, .join_rule = .invite },
    .{ .id = "community", .name = "Community", .alias = "#community:matrix.org", .topic = "Questions and feedback", .members = 42 },
    .{ .id = "product-lab", .name = "Product Lab", .alias = "#product-lab:zatrix.dev", .topic = "Things we try out", .members = 19, .join_rule = .knock, .is_space = true },
};

pub const Action = union(enum) {
    none,
    open_room: Text,
    open_space: Text,
    /// Slices stay valid until the next call of this view.
    submit: Request,
    back_to_timeline,
    /// Open a dialog about the Space, or at Home, or the menu of all of them.
    create: Create.Kind,
    create_menu,
    /// Invite people to the Space, or change its settings.
    invite,
    settings,
    /// Open the menu of a joined room or Space.
    menu: Text,
};

/// Rooms of one Space or of one public search, loaded page by page.
const Listing = struct {
    const Source = enum { none, space, public };

    arena: std.heap.ArenaAllocator = .init(gpa),
    source: Source = .none,
    space_id: Text = "",
    search: Inbox.Action.PublicRooms = .{},
    // ponytail: every loaded row is drawn and appending is linear. Virtualize if directories get long.
    rooms: std.ArrayList(Room) = .empty,
    links: std.ArrayList(Inbox.Action.Link) = .empty,
    next_batch: ?Text = null,
    /// Token of the request in flight or failed, for Retry.
    token: ?Text = null,
    pending: ?u64 = null,
    /// The first page is still to be asked for.
    is_due: bool = false,
    failure: ?Inbox.Action.Failure.Kind = null,

    fn append(self: *Listing, page: Inbox.Action.Directory) !void {
        const a = self.arena.allocator();
        outer: for (page.rooms) |room| {
            for (self.rooms.items) |known| if (std.mem.eql(u8, known.id, room.id)) continue :outer;
            try self.rooms.append(a, try Inbox.Action.clone(a, room));
        }
        for (page.links) |link| try self.links.append(a, try Inbox.Action.clone(a, link));
        self.next_batch = if (page.next_batch) |token| try a.dupe(u8, token) else null;
    }

    fn request(self: *const Listing, token: ?Text) Request {
        if (self.source == .space) return .{ .space_hierarchy = .{ .room_id = self.space_id, .from = token } };
        var search = self.search;
        search.since = token;
        return .{ .public_rooms = search };
    }

    fn via(self: *const Listing, room: Room) []const Text {
        if (room.via.len > 0) return room.via;
        for (self.links.items) |link| if (std.mem.eql(u8, link.room_id, room.id)) return link.via;
        return &.{};
    }
};

/// A room of a Space among the others that the same Space lists.
const Sibling = struct {
    child: Inbox.SpaceChild,
    /// What decides without an order: the name if the listing has one.
    name: Text,

    fn isBefore(_: void, x: Sibling, y: Sibling) bool {
        return switch (Children.compare(x.child.order, y.child.order)) {
            .eq => switch (std.ascii.orderIgnoreCase(x.name, y.name)) {
                .eq => std.mem.lessThan(u8, x.child.id, y.child.id),
                else => |order| order == .lt,
            },
            else => |order| order == .lt,
        };
    }
};

/// A row of the listing.
const Entry = struct {
    room: Room,
    suggested: bool = false,
    /// The Space itself lists it, so its place there can be changed.
    is_child: bool = false,
    /// Nesting depth below the open Space (0 = direct child).
    depth: u16 = 0,
};

/// The rows of a listing: every room below the Space that lists it, each only once.
const Arrangement = struct {
    /// What the Space itself lists, also rooms that the listing does not have.
    siblings: []const Sibling = &.{},
    entries: []const Entry,

    // ponytail: each Space goes through all links in every frame. Group them once if directories get long.
    fn of(a: std.mem.Allocator, listing: *const Listing, children: []const Inbox.SpaceChild) error{OutOfMemory}!Arrangement {
        var rest: std.array_hash_map.String(Room) = .empty;
        // The hierarchy starts with the Space itself.
        for (listing.rooms.items) |room| if (!std.mem.eql(u8, room.id, listing.space_id)) try rest.put(a, room.id, room);
        const siblings = try sorted(a, rest, children);
        var entries: std.ArrayList(Entry) = .empty;
        // The next one is at the end. A Space can list one that lists it, but no room comes twice.
        var stack: std.ArrayList(Entry) = .empty;
        try push(a, &stack, rest, siblings, true, 0);
        while (stack.pop()) |entry| {
            if (!rest.orderedRemove(entry.room.id)) continue;
            try entries.append(a, entry);
            if (!entry.room.is_space) continue;
            var below: std.ArrayList(Inbox.SpaceChild) = .empty;
            next: for (listing.links.items) |link| {
                if (!std.mem.eql(u8, link.space_id, entry.room.id)) continue;
                // What the Space itself lists stays at the place that it has there.
                for (siblings) |sibling| if (std.mem.eql(u8, sibling.child.id, link.room_id)) continue :next;
                try below.append(a, .{ .id = link.room_id, .order = link.order, .suggested = link.suggested });
            }
            try push(a, &stack, rest, try sorted(a, rest, below.items), false, entry.depth +| 1);
        }
        for (rest.values()) |room| try entries.append(a, .{ .room = room });
        return .{ .siblings = siblings, .entries = entries.items };
    }

    fn sorted(a: std.mem.Allocator, rooms: std.array_hash_map.String(Room), children: []const Inbox.SpaceChild) error{OutOfMemory}![]const Sibling {
        const siblings = try a.alloc(Sibling, children.len);
        for (siblings, children) |*sibling, child| sibling.* = .{ .child = child, .name = if (rooms.get(child.id)) |room| nameOf(room) else child.id };
        std.mem.sort(Sibling, siblings, {}, Sibling.isBefore);
        return siblings;
    }

    fn push(a: std.mem.Allocator, stack: *std.ArrayList(Entry), rooms: std.array_hash_map.String(Room), siblings: []const Sibling, is_child: bool, depth: u16) error{OutOfMemory}!void {
        var index = siblings.len;
        while (index > 0) {
            index -= 1;
            const child = siblings[index].child;
            if (rooms.get(child.id)) |room| try stack.append(a, .{ .room = room, .suggested = child.suggested, .is_child = is_child, .depth = depth });
        }
    }

    /// The next room in the direction that the listing shows and the Space itself lists.
    fn neighbour(self: Arrangement, id: Text, up: bool) ?Text {
        var before: ?Text = null;
        var is_past = false;
        for (self.entries) |entry| {
            if (!entry.is_child) continue;
            if (is_past) return entry.room.id;
            if (std.mem.eql(u8, entry.room.id, id)) {
                if (up) return before;
                is_past = true;
            }
            before = entry.room.id;
        }
        return null;
    }

    /// What puts the room on the other side of its neighbour.
    fn move(self: Arrangement, a: std.mem.Allocator, id: Text, up: bool) error{OutOfMemory}![]const Children.Change {
        const other = self.neighbour(id, up) orelse return &.{};
        var list: std.ArrayList(Sibling) = .empty;
        const moved = for (self.siblings) |sibling| {
            if (std.mem.eql(u8, sibling.child.id, id)) break sibling;
        } else return &.{};
        var to: usize = 0;
        for (self.siblings) |sibling| {
            if (std.mem.eql(u8, sibling.child.id, id)) continue;
            const is_other = std.mem.eql(u8, sibling.child.id, other);
            if (is_other and up) {
                to = list.items.len;
                try list.append(a, moved);
            }
            try list.append(a, sibling);
            if (is_other and !up) {
                to = list.items.len;
                try list.append(a, moved);
            }
        }
        const orders = try a.alloc(?Text, list.items.len);
        for (orders, list.items) |*order, sibling| order.* = sibling.child.order;
        const placed = try Children.place(a, orders, to);
        const changes = try a.alloc(Children.Change, placed.len);
        for (changes, placed) |*change, new| change.* = .{ .room_id = list.items[new.index].child.id, .order = new.order };
        return changes;
    }
};

fn nameOf(room: Room) Text {
    return room.name orelse room.alias orelse room.id;
}

/// A join or knock of a listed room.
const Answer = struct {
    room_id: []u8,
    action_id: u64,
    knock: bool,
    is_space: bool,
    state: union(enum) { pending, done, failed: Inbox.Action.Failure.Kind } = .pending,
};

filter: ui.TextBuffer = .{},
search: ui.TextBuffer = .{},
server: ui.TextBuffer = .{},
listing: Listing = .{},
answers: std.ArrayList(Answer) = .empty,
/// Collapsed sub-space rows in the Space Overview tree, keyed by hash of room ID.
folded: std.AutoHashMapUnmanaged(u64, void) = .empty,

pub fn deinit(self: *SpaceOverview) void {
    for (self.buffers()) |buffer| buffer.deinit();
    self.listing.arena.deinit();
    for (self.answers.items) |item| gpa.free(item.room_id);
    self.answers.deinit(gpa);
    self.folded.deinit(gpa);
}

fn isFolded(self: *const SpaceOverview, id: Text) bool {
    return self.folded.contains(std.hash.Wyhash.hash(0, id));
}

fn toggleFold(self: *SpaceOverview, id: Text) void {
    const key = std.hash.Wyhash.hash(0, id);
    if (self.folded.remove(key)) return;
    self.folded.put(gpa, key, {}) catch {};
}

pub fn buffers(self: *SpaceOverview) [3]*ui.TextBuffer {
    return .{ &self.filter, &self.search, &self.server };
}

/// Forgets the listing, so a late page of it is ignored.
pub fn leave(self: *SpaceOverview) void {
    _ = self.listing.arena.reset(.free_all);
    self.listing = .{ .arena = self.listing.arena };
}

/// Fills the listing of a Space in `--preview`, which has no server.
pub fn showPreview(self: *SpaceOverview, space_id: Text, rooms: []const Room) void {
    if (self.listing.source != .none) return;
    self.listing.source = .space;
    self.listing.space_id = space_id;
    self.listing.append(.{ .rooms = rooms }) catch {};
}

fn answer(self: *SpaceOverview, room_id: Text) ?*Answer {
    for (self.answers.items) |*item| if (std.mem.eql(u8, item.room_id, room_id)) return item;
    return null;
}

/// Records the action of a submitted request. A null `id` means the worker refused it.
pub fn submitted(self: *SpaceOverview, request: Request, id: ?u64) void {
    switch (request) {
        .space_hierarchy, .public_rooms => {
            self.listing.pending = id;
            self.listing.is_due = false;
            self.listing.failure = if (id == null) .internal else null;
        },
        .join_room => |r| self.track(r.room, id, false),
        .knock_room => |r| self.track(r.room, id, true),
        else => {},
    }
}

fn track(self: *SpaceOverview, room_id: Text, id: ?u64, knock: bool) void {
    const is_space = for (self.listing.rooms.items) |room| {
        if (std.mem.eql(u8, room.id, room_id)) break room.is_space;
    } else return;
    const item = self.answer(room_id) orelse blk: {
        const copy = gpa.dupe(u8, room_id) catch return;
        self.answers.append(gpa, .{ .room_id = copy, .action_id = 0, .knock = knock, .is_space = is_space }) catch return gpa.free(copy);
        break :blk &self.answers.items[self.answers.items.len - 1];
    };
    item.action_id = id orelse 0;
    item.state = if (id == null) .{ .failed = .internal } else .pending;
}

pub const Completion = union(enum) {
    /// Not from this screen, or one that the workspace also handles.
    other,
    handled,
    notice: Text,
};

pub fn complete(self: *SpaceOverview, action: *const Inbox.Action) Completion {
    const outcome = action.outcome.?;
    switch (action.request) {
        .space_hierarchy, .public_rooms => {
            // A page of a listing the user already left.
            if (self.listing.pending != action.id) return .handled;
            self.listing.pending = null;
            switch (outcome) {
                .directory => |page| self.listing.append(page) catch {
                    self.listing.failure = .internal;
                },
                .failed => |failure| self.listing.failure = failure.kind,
                else => {},
            }
            return .handled;
        },
        .join_room, .knock_room => {
            for (self.answers.items) |*item| {
                if (item.action_id != action.id) continue;
                if (outcome == .failed) {
                    item.state = .{ .failed = outcome.failed.kind };
                    return .other;
                }
                item.state = .done;
                // A knock joins nothing, and a Space is no room to open.
                if (item.knock) return .{ .notice = i18n.mark("Request sent") };
                if (item.is_space) return .{ .notice = i18n.mark("Joined Space") };
            }
            return .other;
        },
        .link_child => {
            if (outcome == .failed) return .other;
            if (self.listing.source == .space) self.leave();
            return .handled;
        },
        else => return .other,
    }
}

pub const Data = struct {
    /// The selected Space, or null for Home.
    space: ?Inbox.Space,
    rooms: []const Inbox.Room,
    spaces: []const Inbox.Space,
    status_notice: ?Text,
    /// There is a server.
    is_live: bool = true,
    avatars: *Avatars,
};

pub fn view(self: *SpaceOverview, c: *ui.Context, sys: design.System, data: Data) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    // A Space loads as soon as it is shown. Home keeps the public results.
    if (data.space) |space| {
        if (self.listing.source != .space or !std.mem.eql(u8, self.listing.space_id, space.id)) {
            self.leave();
            if (self.listing.arena.allocator().dupe(u8, space.id)) |id| {
                self.listing.source = .space;
                self.listing.space_id = id;
                self.listing.is_due = true;
            } else |_| {}
        }
    } else if (self.listing.source == .space) self.leave();

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    {
        const header = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (design.backButton(c, sys, "sp-back", compact, sys.t("Back to timeline"))) {
            action = .back_to_timeline;
        }
        design.icon(c, .spaces, 16, tk.on_surface_variant);
        const title = if (data.space) |space| c.print("{s}", .{design.clip(space.title)}) else sys.t("Rooms and Spaces");
        ui.text(c, title, .{ .size = sys.size(.message), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        if (data.space == null) {
            if (!compact and ui.button(c, sys.t("Join a room"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) action = .{ .create = .join };
            if (ui.button(c, sys.t("Create"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked) action = .create_menu;
        }
        if (data.space != null and data.is_live) {
            // The room list has it in a wide window.
            if (compact and design.iconButton(c, "sp-create", .plus, false, sys, sys.t("Create or join"))) action = .create_menu;
        }
        header.end();
    }
    design.hLine(c, tk.outline_variant);

    ui.key(c, if (data.space) |space| space.id else "sp-home");
    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24).gap(20);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(1600).gap(20);
    defer inner.end();

    if (data.status_notice) |msg| design.statusChip(c, sys, msg, .info);

    if (data.space) |space| {
        {
            const banner = if (compact)
                ui.div(c).column().wFull().p(16).gap(12).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1)
            else
                ui.div(c).row().wFull().p(16).itemsCenter().justifyBetween().gap(16).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
            defer banner.end();
            const left = ui.div(c).row().itemsCenter().gap(12).grow().minW(0);
            {
                const mono = ui.div(c).size(44, 44).rounded(sys.radius).bg(sys.theme.accent).center();
                if (!data.avatars.picture(c, mono, space.avatar_url, 44, sys.radius)) ui.text(c, spaceMonogram(c, space.title), .{ .size = 15, .weight = .bold, .color = sys.theme.accent_text });
                mono.end();
            }
            {
                const info = ui.div(c).column().gap(3).grow().minW(0);
                ui.text(c, design.clip(space.title), .{ .size = sys.size(.heading), .weight = .bold, .truncate = .ellipsis });
                // The listing starts with the Space itself.
                const about: ?Room = for (self.listing.rooms.items) |r| {
                    if (std.mem.eql(u8, r.id, space.id)) break r;
                } else null;
                if (about) |a| if (a.alias) |alias| ui.text(c, design.clip(alias), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                if (about) |a| if (a.topic) |topic| ui.text(c, design.clipTo(topic, 300), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .max_lines = 2 });
                info.end();
            }
            left.end();

            var listed_rooms: usize = 0;
            for (self.listing.rooms.items) |r| {
                if (!std.mem.eql(u8, r.id, space.id)) listed_rooms += 1;
            }
            var joined_in_space: usize = 0;
            for (data.rooms) |r| {
                if (space.contains(r.id)) joined_in_space += 1;
            }
            const facts = ui.div(c).row().itemsCenter().gap(16).wrapRows(12);
            defer facts.end();
            const stats = ui.div(c).row().itemsCenter().gap(16);
            if (space.room.joined_member_count > 0) {
                const s0 = ui.div(c).column().gap(1);
                ui.text(c, c.print("{d}", .{space.room.joined_member_count}), .{ .size = sys.size(.message), .weight = .semibold });
                ui.text(c, sys.t("Members"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                s0.end();
                ui.div(c).w(1).h(28).bg(tk.surface_highest).end();
            }
            {
                const s1 = ui.div(c).column().gap(1);
                ui.text(c, c.print("{d}", .{@max(listed_rooms, space.children.len)}), .{ .size = sys.size(.message), .weight = .semibold });
                ui.text(c, sys.t("Rooms"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                s1.end();
            }
            ui.div(c).w(1).h(28).bg(tk.surface_highest).end();
            {
                const s2 = ui.div(c).column().gap(1);
                ui.text(c, c.print("{d}", .{joined_in_space}), .{ .size = sys.size(.message), .weight = .semibold, .color = tk.success });
                ui.text(c, sys.t("Joined"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                s2.end();
            }
            stats.end();
            if (data.is_live) {
                const buttons = ui.div(c).row().itemsCenter().gap(8);
                defer buttons.end();
                if (design.actionButton(c, sys, "sp-invite", .user_plus, sys.t("Invite people"), .{ .style = .primary })) action = .invite;
                if (design.actionButton(c, sys, "sp-settings", .settings, sys.t("Space settings"), .{ .icon_only = true })) action = .settings;
            }
        }
        {
            const bar = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12).wrapRows(8);
            ui.text(c, sys.t("Rooms in this Space"), .{ .size = sys.size(.title), .weight = .semibold });
            self.filterField(c, sys, compact);
            bar.end();
        }
        self.viewListing(c, sys, data, &action);
        if (self.listing.is_due) {
            // What was clicked goes first, and the next frame asks.
            if (action == .none) action = .{ .submit = self.listing.request(null) } else c.frameIn(0);
        }
        return action;
    }

    ui.text(c, sys.t("Explore public rooms"), .{ .size = sys.size(.title), .weight = .semibold });
    {
        const row = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        const by_term = ui.textField(c, &self.search, .{ .placeholder = sys.t("Search name, topic or alias"), .width = .fill, .size = sys.size(.label) }).submitted;
        const by_server = ui.textField(c, &self.server, .{ .placeholder = sys.t("Server (optional)"), .width = .fill, .size = sys.size(.label) }).submitted;
        const clicked = ui.button(c, sys.t("Search"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked;
        if (by_term or by_server or clicked) if (self.startSearch()) |request| {
            action = .{ .submit = request };
        };
    }
    if (self.listing.source == .public) self.viewListing(c, sys, data, &action);

    if (data.spaces.len > 0) {
        ui.text(c, sys.t("Your Spaces"), .{ .size = sys.size(.title), .weight = .semibold });
        const table = tableBox(c, sys);
        defer table.end();
        for (data.spaces, 0..) |space, index| {
            if (index > 0) design.hLine(c, tk.outline_variant);
            const row = Row.begin(c, sys, c.print("space:{s}", .{space.id}), space.title, false, null, false, true);
            data.avatars.space(c, sys, space.avatar_url, space.title, 28);
            const col = ui.div(c).column().grow().minW(0);
            ui.text(c, design.clip(space.title), .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
            if (space.room.joined_member_count > 0) ui.text(c, sys.count(c, space.room.joined_member_count, "1 member", "{d} members"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
            col.end();
            row.main.end();
            row.end(c, data, space.id, true, &action);
        }
    }

    {
        const bar = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12).wrapRows(8);
        ui.text(c, sys.fmt(c, "Joined rooms ({d})", .{data.rooms.len}), .{ .size = sys.size(.title), .weight = .semibold });
        self.filterField(c, sys, compact);
        bar.end();
    }
    {
        const table = tableBox(c, sys);
        defer table.end();
        var shown: usize = 0;
        for (data.rooms) |room| {
            if (!self.matches(&.{ room.title, room.id })) continue;
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            const row = Row.begin(c, sys, room.id, room.title, room.encrypted, room.rtc, room.is_call, true);
            viewMark(c, sys, data.avatars, room.avatar_url, room.title, room.is_call);
            const col = ui.div(c).column().grow().minW(0).gap(2);
            const name = ui.div(c).row().wFull().itemsCenter().gap(6);
            if (room.avatar_url != null and room.is_call) RtcRoomBadge.mark(c, sys, 12);
            ui.text(c, design.clip(room.title), .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
            if (room.rtc) |summary| RtcRoomBadge.view(c, sys, summary);
            name.end();
            const members = sys.count(c, room.joined_member_count, "1 member", "{d} members");
            const topic = design.clip(std.mem.trim(u8, room.topic, " \t\r\n"));
            const about = if (topic.len == 0) members else if (room.joined_member_count == 0) topic else c.print("{s} · {s}", .{ members, topic });
            if (room.joined_member_count > 0 or topic.len > 0) ui.text(c, about, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
            col.end();
            row.main.end();
            row.end(c, data, room.id, false, &action);
        }
        if (shown == 0) self.viewEmpty(c, sys, if (data.rooms.len == 0) sys.t("No joined rooms yet") else sys.t("No matching rooms"));
    }
    return action;
}

/// A row of a list. One of a joined room or Space opens it, wherever it is clicked, except on the
/// controls that follow `main`.
const Row = struct {
    box: ui.Div,
    main: ui.Div,
    opened: bool,

    fn begin(c: *ui.Context, sys: design.System, key: Text, title: Text, encrypted: bool, call: ?RtcRoomBadge.RtcSummary, is_call: bool, is_joined: bool) Row {
        return beginStyled(c, sys, key, title, encrypted, call, is_call, is_joined, null);
    }

    fn beginCard(c: *ui.Context, sys: design.System, key: Text, title: Text, encrypted: bool, call: ?RtcRoomBadge.RtcSummary, is_call: bool, is_joined: bool, is_space: bool) Row {
        return beginStyled(c, sys, key, title, encrypted, call, is_call, is_joined, if (is_space) sys.tokens.surface else sys.tokens.surface_low);
    }

    fn beginStyled(c: *ui.Context, sys: design.System, key: Text, title: Text, encrypted: bool, call: ?RtcRoomBadge.RtcSummary, is_call: bool, is_joined: bool, card_bg: ?ui.Color) Row {
        ui.key(c, key);
        var box = if (card_bg) |bg|
            ui.div(c).row().w(0).grow().minW(0).px(12).itemsCenter().gap(12).rounded(sys.radius).bg(bg).border(sys.tokens.outline_variant).borderW(1)
        else
            ui.div(c).row().wFull().px(14).itemsCenter().gap(12);
        if (is_joined) box = box.hover(sys.tokens.surface_high).control();
        // The edges around the button, which is the part that has the keyboard.
        const by_edge = is_joined and c.interact(box.index, .{}).clicked;
        ui.key(c, "row-main");
        const main = ui.div(c).row().grow().minW(0).py(10).itemsCenter().gap(12);
        if (!is_joined) return .{ .box = box, .main = main, .opened = false };
        ui.access.describe(c, main.index, .{ .role = .button, .label = sys.fmt(c, "Open {s}{s}", .{ design.clip(title), c.print("{s}{s}", .{ RtcRoomBadge.rowLabel(c, sys, call, is_call), if (encrypted) sys.t(", Encrypted") else "" }) }) });
        const by_button = c.interact(main.index, .{ .focusable = true }).clicked;
        return .{ .box = box, .main = main.control(), .opened = by_edge or by_button };
    }

    /// For a joined one, after `main` and the controls ended.
    fn end(self: Row, c: *ui.Context, data: Data, id: Text, is_space: bool, action: *Action) void {
        self.box.end();
        if (self.opened) action.* = if (is_space) .{ .open_space = id } else .{ .open_room = id };
        if (data.is_live and ContextMenu.asked(c, self.box) != null) action.* = .{ .menu = id };
    }
};

fn startSearch(self: *SpaceOverview) ?Request {
    self.leave();
    const a = self.listing.arena.allocator();
    const term = std.mem.trim(u8, self.search.text(), " \t\r\n");
    const server = std.mem.trim(u8, self.server.text(), " \t\r\n");
    self.listing.search = .{
        .search_term = if (term.len > 0) a.dupe(u8, term) catch return null else null,
        .server = if (server.len > 0) a.dupe(u8, server) catch return null else null,
    };
    self.listing.source = .public;
    return self.listing.request(null);
}

fn viewListing(self: *SpaceOverview, c: *ui.Context, sys: design.System, data: Data, action: *Action) void {
    const tk = sys.tokens;
    const listing = &self.listing;
    // The columns need the width of a desktop window.
    const is_wide = c.size.w >= 1100;
    const topic_w: f32 = if (c.size.w >= 1360) 220 else 130;
    const members_w: f32 = 56;
    const access_w: f32 = 100;
    const action_w: f32 = 100;
    var shown: usize = 0;
    const children = if (data.space) |space| space.children else &.{};
    const rows = Arrangement.of(c.alloc(), listing, children) catch Arrangement{ .entries = &.{} };
    const may_change = data.is_live and data.space != null and data.space.?.can_add;
    const compact = c.size.w < design.space.compact_breakpoint;
    const is_tree = listing.source == .space;
    const is_filtering = is_tree and self.filter.text().len > 0;

    const VisibleEntry = struct {
        entry: Entry,
        descendants: usize = 0,
    };
    var visible: std.ArrayList(VisibleEntry) = .empty;
    var has_tree_gutter = false;
    var hidden_depth: ?u16 = null;
    for (rows.entries, 0..) |entry, idx| {
        const room = entry.room;
        var descendants: usize = 0;
        if (is_tree and room.is_space) {
            for (rows.entries[idx + 1 ..]) |after| {
                if (after.depth <= entry.depth) break;
                descendants += 1;
            }
            if (descendants > 0) has_tree_gutter = true;
        }
        if (is_tree and !is_filtering) {
            if (hidden_depth) |limit| {
                if (entry.depth > limit) continue;
                hidden_depth = null;
            }
            visible.append(c.alloc(), .{ .entry = entry, .descendants = descendants }) catch break;
            if (room.is_space and descendants > 0 and self.isFolded(room.id)) hidden_depth = entry.depth;
        } else {
            if (is_tree and !self.matches(&.{ design.clip(nameOf(room)), design.clip(room.topic orelse ""), room.alias orelse "" })) continue;
            visible.append(c.alloc(), .{ .entry = entry, .descendants = descendants }) catch break;
        }
    }

    if (is_tree) {
        const tree = ui.div(c).column().wFull().gap(6);
        defer tree.end();
        if (is_wide and visible.items.len > 0) {
            const th = ui.div(c).row().wFull().px(12).py(4).itemsCenter().gap(12);
            if (has_tree_gutter) ui.div(c).w(18).h(1).end();
            {
                const box = column(c);
                defer box.end();
                ui.text(c, sys.t("Room"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            }
            cell(c, sys, topic_w, sys.t("Topic"));
            cell(c, sys, members_w, sys.t("Members"));
            cell(c, sys, access_w, sys.t("Who can join"));
            if (may_change) cell(c, sys, controls_w, "");
            cell(c, sys, action_w, "");
            th.end();
        }
        for (visible.items) |item| {
            const entry = item.entry;
            const room = entry.room;
            const name = design.clip(nameOf(room));
            const topic = design.clip(room.topic orelse "");
            shown += 1;
            const depth: u16 = entry.depth;
            const joined: ?Text = joinedId(data, room.id);
            if (joined != null) self.forget(room.id);
            const call: ?RtcRoomBadge.RtcSummary = if (room.is_call) joinedCall(data, room.id) orelse Rtc.directorySummary() else null;
            const url = room.avatar_url orelse joinedPicture(data, room.id);
            // Cap visual indentation while preserving full logical depth for collapse/expand.
            const indent_px: f32 = @as(f32, @floatFromInt(@min(depth, 8))) * 24;
            {
                ui.key(c, c.print("tree:{s}", .{room.id}));
                const outer = ui.div(c).row().wFull().itemsCenter().gap(6);
                defer outer.end();
                if (indent_px > 0) ui.div(c).w(indent_px).h(1).end();
                if (has_tree_gutter) {
                    if (room.is_space and item.descendants > 0 and !is_filtering) {
                        const folded = self.isFolded(room.id);
                        const toggle_label = if (folded) sys.fmt(c, "Expand {s}", .{name}) else sys.fmt(c, "Collapse {s}", .{name});
                        ui.key(c, "fold");
                        const toggle = ui.div(c).size(24, 24).rounded(sys.radius_sm).bg(tk.surface_low).border(tk.outline_variant).borderW(1).hover(tk.surface_high).center().control().tooltip(toggle_label, .{});
                        ui.access.describe(c, toggle.index, .{ .role = .button, .label = toggle_label, .selected = !folded });
                        design.icon(c, if (folded) .chevron_right else .chevron_down, 13, tk.on_surface_variant);
                        toggle.end();
                        if (c.interact(toggle.index, .{ .focusable = true }).clicked) {
                            self.toggleFold(room.id);
                            c.changed = true;
                        }
                    } else {
                        const slot = ui.div(c).size(24, 24).center();
                        if (depth > 0) ui.div(c).size(6, 6).roundedFull().border(tk.outline_variant).borderW(1).end();
                        slot.end();
                    }
                }
                const row = Row.beginCard(c, sys, c.print("dir:{s}", .{room.id}), name, room.encrypted and !room.is_space, call, room.is_call, joined != null, room.is_space);
                {
                    const lead = if (is_wide) ui.div(c).row().w(0).grow().minW(0).itemsCenter().gap(10) else ui.div(c).row().grow().minW(0).itemsCenter().gap(10);
                    defer lead.end();
                    if (room.is_space) data.avatars.space(c, sys, url, name, 28) else viewMark(c, sys, data.avatars, url, name, room.is_call);
                    const col = ui.div(c).column().grow().minW(0).gap(2);
                    defer col.end();
                    const title_row = ui.div(c).row().itemsCenter().gap(6).wrapRows(2);
                    if (url != null and room.is_call) RtcRoomBadge.mark(c, sys, 12);
                    ui.text(c, name, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
                    if (call) |summary| RtcRoomBadge.view(c, sys, summary);
                    if (room.is_space) design.badge(c, sys, sys.t("Space"), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
                    if (room.is_space and item.descendants > 0) design.badge(c, sys, c.print("{d}", .{item.descendants}), tk.surface_high, tk.on_surface_variant, null);
                    // Who can change it has the star as a button.
                    if (entry.suggested and !may_change) {
                        const mark = ui.div(c).tooltip(sys.t("Suggested"), .{});
                        ui.access.describe(c, mark.index, .{ .role = .image, .label = sys.t("Suggested") });
                        design.icon(c, .star_filled, 14, tk.lock);
                        mark.end();
                    }
                    title_row.end();
                    if (!is_wide and topic.len > 0) ui.text(c, topic, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
                    if (room.alias) |alias| ui.text(c, design.clip(alias), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                    if (self.answer(room.id)) |ans| if (ans.state == .failed) {
                        ui.text(c, sys.fmt(c, "Action failed: {s}", .{sys.tr(ans.state.failed.text())}), .{ .size = sys.size(.caption), .color = tk.info, .wrap = true });
                    };
                }
                if (!is_wide) ui.text(c, sys.count(c, room.members, "1 member", "{d} members"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant }) else {
                    {
                        const box = ui.div(c).column().w(topic_w);
                        defer box.end();
                        ui.text(c, if (topic.len > 0) topic else "–", .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .max_lines = 2 });
                    }
                    cell(c, sys, members_w, c.print("{d}", .{room.members}));
                    cell(c, sys, access_w, switch (room.join_rule) {
                        .public => sys.t("Public"),
                        .restricted => sys.t("Space members"),
                        .knock, .knock_restricted => sys.t("On request"),
                        .invite => sys.t("Invited people"),
                        else => sys.t("Private"),
                    });
                }
                row.main.end();
                if (may_change and !compact) self.viewControls(c, sys, data.space.?.id, rows, entry, name, action);
                const end = (if (is_wide) ui.div(c).row().w(action_w) else ui.div(c).row()).itemsCenter().justifyEnd().gap(4);
                if (joined != null) ui.text(c, sys.t("Joined"), .{ .size = sys.size(.label), .color = tk.on_surface_variant }) else self.viewRoomAction(c, sys, room, action);
                end.end();
                if (joined) |id| row.end(c, data, id, room.is_space, action) else row.box.end();
            }
            if (may_change and compact and entry.is_child) {
                const below = ui.div(c).row().wFull().px(14).pb(4).justifyEnd();
                self.viewControls(c, sys, data.space.?.id, rows, entry, name, action);
                below.end();
            }
        }
        if (shown == 0 and listing.pending == null and !listing.is_due and listing.failure == null) {
            const box = tableBox(c, sys);
            self.viewEmpty(c, sys, if (listing.next_batch != null) sys.t("No rooms on this page") else sys.t("No rooms to show"));
            box.end();
        }
    } else {
        const table = tableBox(c, sys);
        defer table.end();
        if (is_wide) {
            const th = ui.div(c).row().wFull().px(14).py(7).itemsCenter().gap(12).bg(tk.surface);
            for ([_]Text{ sys.t("Room"), sys.t("Topic") }) |label| {
                const box = column(c);
                defer box.end();
                ui.text(c, label, .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            }
            cell(c, sys, members_w, sys.t("Members"));
            cell(c, sys, access_w, sys.t("Who can join"));
            if (may_change) cell(c, sys, controls_w, "");
            cell(c, sys, action_w, "");
            th.end();
            design.hLine(c, tk.outline_variant);
        }
        for (visible.items) |item| {
            const entry = item.entry;
            const room = entry.room;
            const name = design.clip(nameOf(room));
            const topic = design.clip(room.topic orelse "");
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            // Its strings outlive those of the listing, which a click can replace.
            const joined: ?Text = joinedId(data, room.id);
            if (joined != null) self.forget(room.id);
            const call: ?RtcRoomBadge.RtcSummary = if (room.is_call) joinedCall(data, room.id) orelse Rtc.directorySummary() else null;
            const row = Row.begin(c, sys, c.print("dir:{s}", .{room.id}), name, room.encrypted and !room.is_space, call, room.is_call, joined != null);
            const url = room.avatar_url orelse joinedPicture(data, room.id);
            {
                const lead = if (is_wide) ui.div(c).row().w(0).grow().minW(0).itemsCenter().gap(10) else ui.div(c).row().grow().minW(0).itemsCenter().gap(10);
                defer lead.end();
                if (room.is_space) data.avatars.space(c, sys, url, name, 28) else viewMark(c, sys, data.avatars, url, name, room.is_call);
                const col = ui.div(c).column().grow().minW(0).gap(2);
                defer col.end();
                const title_row = ui.div(c).row().itemsCenter().gap(6).wrapRows(2);
                if (url != null and room.is_call) RtcRoomBadge.mark(c, sys, 12);
                ui.text(c, name, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
                if (call) |summary| RtcRoomBadge.view(c, sys, summary);
                if (room.is_space) design.badge(c, sys, sys.t("Space"), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
                if (entry.suggested and !may_change) {
                    const mark = ui.div(c).tooltip(sys.t("Suggested"), .{});
                    ui.access.describe(c, mark.index, .{ .role = .image, .label = sys.t("Suggested") });
                    design.icon(c, .star_filled, 14, tk.lock);
                    mark.end();
                }
                title_row.end();
                if (!is_wide and topic.len > 0) ui.text(c, topic, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
                if (room.alias) |alias| ui.text(c, design.clip(alias), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                if (self.answer(room.id)) |ans| if (ans.state == .failed) {
                    ui.text(c, sys.fmt(c, "Action failed: {s}", .{sys.tr(ans.state.failed.text())}), .{ .size = sys.size(.caption), .color = tk.info, .wrap = true });
                };
            }
            if (!is_wide) ui.text(c, sys.count(c, room.members, "1 member", "{d} members"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant }) else {
                {
                    const box = column(c);
                    defer box.end();
                    ui.text(c, if (topic.len > 0) topic else "–", .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .max_lines = 2 });
                }
                cell(c, sys, members_w, c.print("{d}", .{room.members}));
                cell(c, sys, access_w, switch (room.join_rule) {
                    .public => sys.t("Public"),
                    .restricted => sys.t("Space members"),
                    .knock, .knock_restricted => sys.t("On request"),
                    .invite => sys.t("Invited people"),
                    else => sys.t("Private"),
                });
            }
            row.main.end();
            if (may_change and !compact) self.viewControls(c, sys, data.space.?.id, rows, entry, name, action);
            const end = (if (is_wide) ui.div(c).row().w(action_w) else ui.div(c).row()).itemsCenter().justifyEnd().gap(4);
            if (joined != null) ui.text(c, sys.t("Joined"), .{ .size = sys.size(.label), .color = tk.on_surface_variant }) else self.viewRoomAction(c, sys, room, action);
            end.end();
            if (joined) |id| row.end(c, data, id, room.is_space, action) else row.box.end();
            if (may_change and compact and entry.is_child) {
                const below = ui.div(c).row().wFull().px(14).pb(6).justifyEnd();
                self.viewControls(c, sys, data.space.?.id, rows, entry, name, action);
                below.end();
            }
        }
        if (shown == 0 and listing.pending == null and !listing.is_due and listing.failure == null) {
            self.viewEmpty(c, sys, if (listing.next_batch != null) sys.t("No rooms on this page") else sys.t("No rooms to show"));
        }
    }
    if (listing.pending != null or listing.is_due) {
        ui.text(c, sys.t("Loading rooms…"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
    } else if (listing.failure) |kind| {
        ui.text(c, sys.fmt(c, "Could not load rooms: {s}", .{sys.tr(kind.text())}), .{ .size = sys.size(.label), .color = tk.info, .wrap = true });
        if (ui.button(c, sys.t("Retry"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) {
            action.* = .{ .submit = listing.request(listing.token) };
        }
    } else if (listing.next_batch) |next| {
        if (ui.button(c, sys.t("Load more"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) {
            listing.token = next;
            action.* = .{ .submit = listing.request(next) };
        }
    }
}

const controls_w = 94;

/// What a moderator of the Space can change about a room in it.
fn viewControls(self: *const SpaceOverview, c: *ui.Context, sys: design.System, space_id: Text, rows: Arrangement, entry: Entry, name: Text, action: *Action) void {
    const id = entry.room.id;
    ui.key(c, c.print("controls:{s}", .{id}));
    const box = ui.div(c).row().w(controls_w).itemsCenter().justifyEnd().gap(2);
    defer box.end();
    if (!entry.is_child) return;
    // A place among rooms that the filter hides would surprise.
    if (self.filter.text().len == 0) {
        for ([_]bool{ true, false }) |up| {
            if (rows.neighbour(id, up) == null) {
                ui.div(c).size(30, 30).end();
                continue;
            }
            const label = if (up) sys.fmt(c, "Move {s} up", .{name}) else sys.fmt(c, "Move {s} down", .{name});
            if (!design.iconButton(c, if (up) "up" else "down", if (up) .chevron_up else .chevron_down, false, sys, label)) continue;
            const changes = rows.move(c.alloc(), id, up) catch return;
            if (changes.len > 0) action.* = .{ .submit = .{ .update_space_children = .{ .space_id = space_id, .changes = changes } } };
        }
    }
    const label = if (entry.suggested) sys.fmt(c, "Do not suggest {s}", .{name}) else sys.fmt(c, "Suggest {s}", .{name});
    if (design.tintedButton(c, "suggest", if (entry.suggested) .star_filled else .star, entry.suggested, sys, label, if (entry.suggested) sys.tokens.lock else sys.tokens.on_surface_variant)) {
        const changes = c.alloc().dupe(Children.Change, &.{.{ .room_id = id, .suggested = !entry.suggested }}) catch return;
        action.* = .{ .submit = .{ .update_space_children = .{ .space_id = space_id, .changes = changes } } };
    }
}

fn joinedId(data: Data, id: Text) ?Text {
    for (data.rooms) |room| if (std.mem.eql(u8, room.id, id)) return room.id;
    for (data.spaces) |space| if (std.mem.eql(u8, space.id, id)) return space.id;
    return null;
}

fn joinedCall(data: Data, id: Text) ?RtcRoomBadge.RtcSummary {
    return for (data.rooms) |room| {
        if (std.mem.eql(u8, room.id, id)) break room.rtc;
    } else null;
}

/// The listing leaves out what the server does not tell others.
fn joinedPicture(data: Data, id: Text) ?Text {
    for (data.rooms) |room| if (std.mem.eql(u8, room.id, id)) return room.avatar_url;
    for (data.spaces) |space| if (std.mem.eql(u8, space.id, id)) return space.avatar_url;
    return null;
}

/// The picture of a room, or an icon as wide as one, so that the names line up.
fn viewMark(c: *ui.Context, sys: design.System, avatars: *Avatars, url: ?Text, title: Text, is_call: bool) void {
    if (url != null) return avatars.space(c, sys, url, title, 28);
    const mark = ui.div(c).row().w(28).justifyCenter();
    design.roomIcon(c, sys, false, is_call, 14);
    mark.end();
}

/// How to get into a room that is not joined.
fn viewRoomAction(self: *SpaceOverview, c: *ui.Context, sys: design.System, room: Room, action: *Action) void {
    const tk = sys.tokens;
    const item = self.answer(room.id);
    const busy = item != null and item.?.state != .failed;
    const knock = room.join_rule == .knock or room.join_rule == .knock_restricted;
    if (knock and item != null and item.?.state == .done) {
        ui.text(c, sys.t("Request sent"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        return;
    }
    switch (room.join_rule) {
        .public, .restricted, .knock, .knock_restricted => {
            const label = if (knock) sys.t("Request to join") else if (busy) sys.t("Joining…") else sys.t("Join");
            if (ui.button(c, label, .{ .variant = .primary, .size = sys.size(.label), .disabled = busy, .focusable = true }).clicked) {
                const request: matrix.rooms.JoinRequest = .{ .room = room.id, .via = self.listing.via(room) };
                action.* = .{ .submit = if (knock) .{ .knock_room = request } else .{ .join_room = request } };
            }
        },
        .invite => ui.text(c, sys.t("Invite only"), .{ .size = sys.size(.label), .color = tk.on_surface_variant }),
        else => ui.text(c, sys.t("Private"), .{ .size = sys.size(.label), .color = tk.on_surface_variant }),
    }
}

/// Sync delivered the room, so a later leave offers Join again.
fn forget(self: *SpaceOverview, room_id: Text) void {
    for (self.answers.items, 0..) |item, index| {
        if (!std.mem.eql(u8, item.room_id, room_id)) continue;
        gpa.free(item.room_id);
        _ = self.answers.orderedRemove(index);
        return;
    }
}

fn matches(self: *const SpaceOverview, texts: []const Text) bool {
    const query = self.filter.text();
    if (query.len == 0) return true;
    for (texts) |text| if (std.ascii.findIgnoreCase(text, query) != null) return true;
    return false;
}

fn filterField(self: *SpaceOverview, c: *ui.Context, sys: design.System, compact: bool) void {
    const wrap = ui.div(c).w(if (compact) c.size.w - 28 else 240);
    _ = ui.textField(c, &self.filter, .{ .placeholder = sys.t("Filter rooms…"), .width = .fill, .size = sys.size(.label) });
    wrap.end();
}

fn viewEmpty(self: *SpaceOverview, c: *ui.Context, sys: design.System, message: Text) void {
    const empty = ui.div(c).column().wFull().p(24).itemsCenter().gap(8);
    defer empty.end();
    ui.text(c, message, .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant });
    if (self.filter.text().len > 0 and ui.button(c, sys.t("Clear filters"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
        self.filter.set("");
    }
}

/// One of the columns that share the free width of a wide listing.
fn column(c: *ui.Context) ui.Div {
    return ui.div(c).column().w(0).grow().minW(0);
}

fn cell(c: *ui.Context, sys: design.System, w: f32, text: Text) void {
    const box = ui.div(c).w(w);
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
    box.end();
}

fn tableBox(c: *ui.Context, sys: design.System) @TypeOf(ui.div(c)) {
    return ui.div(c).column().wFull().rounded(sys.radius).bg(sys.tokens.surface_low).border(sys.tokens.outline_variant).borderW(1).clip();
}

fn spaceMonogram(c: *ui.Context, title: Text) Text {
    const clean = design.clip(title);
    var words = std.mem.tokenizeAny(u8, clean, " ");
    const w1 = words.next() orelse return "S";
    const len1 = std.unicode.utf8ByteSequenceLength(w1[0]) catch 1;
    const c1 = w1[0..@min(w1.len, len1)];
    if (words.next()) |w2| {
        const len2 = std.unicode.utf8ByteSequenceLength(w2[0]) catch 1;
        return c.print("{s}{s}", .{ c1, w2[0..@min(w2.len, len2)] });
    }
    return c1;
}

test "every room below a Space comes once, after the Space that lists it, in its order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var listing: Listing = .{ .source = .space, .space_id = "!top" };
    defer listing.arena.deinit();
    try listing.append(.{
        .rooms = &.{
            .{ .id = "!top", .name = "Top", .is_space = true },
            .{ .id = "!sub", .name = "Sub", .is_space = true },
            .{ .id = "!x", .name = "X" },
            .{ .id = "!y", .name = "Y" },
            .{ .id = "!b", .name = "b" },
            .{ .id = "!a", .name = "A" },
            .{ .id = "!lost", .name = "Lost" },
        },
        .links = &.{
            .{ .space_id = "!sub", .room_id = "!x", .via = &.{} },
            .{ .space_id = "!sub", .room_id = "!y", .via = &.{}, .order = "a", .suggested = true },
            // Round and round.
            .{ .space_id = "!sub", .room_id = "!top", .via = &.{} },
            .{ .space_id = "!sub", .room_id = "!sub", .via = &.{} },
            .{ .space_id = "!sub", .room_id = "!a", .via = &.{} },
        },
    });
    const children = [_]Inbox.SpaceChild{ .{ .id = "!b" }, .{ .id = "!a" }, .{ .id = "!sub", .order = "z" }, .{ .id = "!hidden", .order = "zz" } };
    const rows = try Arrangement.of(a, &listing, &children);
    var ids: std.ArrayList(u8) = .empty;
    for (rows.entries) |entry| try ids.print(a, "{s}:{d}{s}{s} ", .{ entry.room.id, entry.depth, if (entry.suggested) "+" else "", if (entry.is_child) "" else "-" });
    try std.testing.expectEqualStrings("!sub:0 !y:1+- !x:1- !a:0 !b:0 !lost:0- ", ids.items);

    // It goes past the room that the listing does not have.
    const changes = try rows.move(a, "!sub", false);
    try std.testing.expect(rows.neighbour("!sub", true) == null and rows.neighbour("!b", false) == null);
    try std.testing.expect(changes.len > 0 and (try rows.move(a, "!sub", true)).len == 0);
}

test "SpaceOverview preserves logical traversal depth past 8 levels so deep sub-spaces remain collapsible" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var listing: Listing = .{ .source = .space, .space_id = "!root" };
    defer listing.arena.deinit();
    var rooms: [11]Room = undefined;
    rooms[0] = .{ .id = "!root", .name = "Root", .is_space = true };
    var links: [9]Inbox.Action.Link = undefined;
    for (1..10) |i| {
        const id = try std.fmt.allocPrint(a, "!s{d}", .{i});
        rooms[i] = .{ .id = id, .name = id, .is_space = true };
    }
    rooms[10] = .{ .id = "!leaf", .name = "Leaf", .is_space = false };
    for (1..9) |i| {
        links[i - 1] = .{ .space_id = rooms[i].id, .room_id = rooms[i + 1].id, .via = &.{} };
    }
    links[8] = .{ .space_id = rooms[9].id, .room_id = "!leaf", .via = &.{} };
    try listing.append(.{ .rooms = &rooms, .links = &links });
    const rows = try Arrangement.of(a, &listing, &.{.{ .id = rooms[1].id }});
    try std.testing.expectEqual(10, rows.entries.len);
    for (rows.entries, 0..) |entry, expected_depth| {
        try std.testing.expectEqual(@as(u16, @intCast(expected_depth)), entry.depth);
    }
}
