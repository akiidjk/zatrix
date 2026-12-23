//! The Spaces and directory screen. Home joins, creates and searches the published room list, and a
//! selected Space lists what is below it. Names, topics and aliases are server text of strangers:
//! they are only drawn as text, cut to a bounded single line.
const std = @import("std");
const ui = @import("nanoui").ui;
const matrix = @import("matrix");
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const SpaceOverview = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;
const Request = Inbox.Action.Request;
const Room = Inbox.Action.DirectoryRoom;

/// The Space of `--preview`.
pub const sample_directory = [_]Room{
    .{ .id = "design", .name = "Zatrix design", .alias = "#design-review:zatrix.dev", .topic = "UI refinements, component feedback, and layout critiques", .members = 29, .join_rule = .invite },
    .{ .id = "dev", .name = "Engineering", .alias = "#engineering:zatrix.dev", .topic = "Encrypted desktop client engineering and architecture notes", .members = 14, .join_rule = .invite, .encrypted = true },
    .{ .id = "general", .name = "General", .alias = "#general:zatrix.dev", .topic = "Team coordination, weekly milestones, and workspace updates", .members = 48, .join_rule = .invite },
    .{ .id = "community", .name = "Community", .alias = "#community:matrix.org", .topic = "Open community discussion and feedback", .members = 42 },
    .{ .id = "product-lab", .name = "Product Lab", .alias = "#product-lab:zatrix.dev", .topic = "Early prototypes and user research sessions", .members = 19, .join_rule = .knock, .is_space = true },
};

pub const Action = union(enum) {
    none,
    open_room: Text,
    open_space: Text,
    /// Slices stay valid until the next call of this view.
    submit: Request,
    back_to_timeline,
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

/// A join or knock of a listed room.
const Answer = struct {
    room_id: []u8,
    action_id: u64,
    knock: bool,
    is_space: bool,
    state: union(enum) { pending, done, failed: Inbox.Action.Failure.Kind } = .pending,
};

filter: ui.TextBuffer = .{},
join_input: ui.TextBuffer = .{},
create_input: ui.TextBuffer = .{},
space_name: ui.TextBuffer = .{},
search: ui.TextBuffer = .{},
server: ui.TextBuffer = .{},
create_encrypted: bool = true,
listing: Listing = .{},
answers: std.ArrayList(Answer) = .empty,
create_space_id: ?u64 = null,

pub fn deinit(self: *SpaceOverview) void {
    for (self.buffers()) |buffer| buffer.deinit();
    self.listing.arena.deinit();
    for (self.answers.items) |item| gpa.free(item.room_id);
    self.answers.deinit(gpa);
}

pub fn buffers(self: *SpaceOverview) [6]*ui.TextBuffer {
    return .{ &self.filter, &self.join_input, &self.create_input, &self.space_name, &self.search, &self.server };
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
            self.listing.failure = if (id == null) .internal else null;
        },
        .join_room => |r| self.track(r.room, id, false),
        .knock_room => |r| self.track(r.room, id, true),
        .create_room => |r| if (r.options.creation_content != null) {
            self.create_space_id = id;
        },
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
                if (item.knock) return .{ .notice = "Request sent" };
                if (item.is_space) return .{ .notice = "Joined Space" };
            }
            return .other;
        },
        .create_room => {
            if (self.create_space_id != action.id) return .other;
            self.create_space_id = null;
            if (outcome == .failed) return .other;
            self.space_name.set("");
            return .{ .notice = "Space created" };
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
                action = .{ .submit = self.listing.request(null) };
            } else |_| {}
        }
    } else if (self.listing.source == .space) self.leave();

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    {
        const header = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (compact and design.iconButton(c, "sp-back", .chevron_left, false, sys, "Back")) {
            action = .back_to_timeline;
        }
        design.icon(c, .spaces, 16, tk.on_surface_variant);
        const title = if (data.space) |space| c.print("{s} / Space", .{design.clip(space.title)}) else "Rooms & directory";
        ui.text(c, title, .{ .size = sys.scaleFont(14), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        if (!compact) {
            if (ui.button(c, "Back to timeline", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                action = .back_to_timeline;
            }
        }
        header.end();
    }
    design.hLine(c, tk.outline_variant);

    ui.key(c, if (data.space) |space| space.id else "sp-home");
    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24).gap(20);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(880).gap(20);
    defer inner.end();

    if (data.status_notice) |msg| design.statusChip(c, sys, msg, .info);

    if (data.space) |space| {
        {
            const banner = if (compact)
                ui.div(c).column().wFull().p(16).gap(12).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1)
            else
                ui.div(c).row().wFull().p(16).itemsCenter().justifyBetween().gap(16).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
            defer banner.end();
            const left = ui.div(c).row().itemsCenter().gap(12);
            {
                const mono = ui.div(c).size(44, 44).rounded(sys.radius).bg(sys.theme.accent).center();
                ui.text(c, spaceMonogram(c, space.title), .{ .size = 15, .weight = .bold, .color = sys.theme.accent_text });
                mono.end();
            }
            {
                const info = ui.div(c).column().gap(3);
                ui.text(c, design.clip(space.title), .{ .size = sys.scaleFont(20), .weight = .bold, .truncate = .ellipsis });
                ui.text(c, design.clip(space.id), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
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
            const stats = ui.div(c).row().itemsCenter().gap(16);
            {
                const s1 = ui.div(c).column().gap(1);
                ui.text(c, c.print("{d}", .{listed_rooms}), .{ .size = 14, .weight = .semibold });
                ui.text(c, "Rooms", .{ .size = 11, .color = tk.on_surface_variant });
                s1.end();
            }
            ui.div(c).w(1).h(28).bg(tk.surface_highest).end();
            {
                const s2 = ui.div(c).column().gap(1);
                ui.text(c, c.print("{d}", .{joined_in_space}), .{ .size = 14, .weight = .semibold, .color = tk.success });
                ui.text(c, "Joined", .{ .size = 11, .color = tk.on_surface_variant });
                s2.end();
            }
            stats.end();
        }
        {
            const bar = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
            ui.text(c, "Rooms in this Space", .{ .size = sys.scaleFont(15), .weight = .semibold });
            self.filterField(c, compact);
            bar.end();
        }
        self.viewListing(c, sys, data, &action);
        return action;
    }

    // Join and create.
    {
        const grid = if (compact) ui.div(c).column().wFull().gap(12) else ui.div(c).row().wFull().gap(12);
        defer grid.end();
        {
            const card = design.sectionCard(c, sys);
            defer card.end();
            ui.text(c, "Join a room", .{ .size = sys.scaleFont(14), .weight = .semibold });
            ui.text(c, "Enter a room alias (#room:server) or room ID (!id:server).", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
            if (inputRow(c, &self.join_input, "#room:example.org", "Join room")) |target| {
                action = .{ .submit = .{ .join_room = .{ .room = target } } };
            }
        }
        {
            const card = design.sectionCard(c, sys);
            defer card.end();
            ui.text(c, "Create a room", .{ .size = sys.scaleFont(14), .weight = .semibold });
            const name = inputRow(c, &self.create_input, "Room name", "Create");
            if (Inbox.Crypto.enabled) {
                _ = ui.checkbox(c, "Enable end-to-end encryption", &self.create_encrypted);
            } else {
                self.create_encrypted = false;
            }
            if (name) |text| action = .{ .submit = .{ .create_room = .{ .options = .{ .name = text }, .encrypted = self.create_encrypted and Inbox.Crypto.enabled } } };
        }
    }
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        ui.text(c, "Create a Space", .{ .size = sys.scaleFont(14), .weight = .semibold });
        if (inputRow(c, &self.space_name, "Space name", "Create Space")) |name| {
            // A Space holds no messages, so it is never encrypted.
            action = .{ .submit = .{ .create_room = .{ .options = .{ .name = name, .creation_content = matrix.rooms.space_creation_content } } } };
        }
    }

    ui.text(c, "Explore public rooms", .{ .size = sys.scaleFont(15), .weight = .semibold });
    {
        const row = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        const by_term = ui.textField(c, &self.search, .{ .placeholder = "Search name, topic or alias", .width = .fill, .size = 12 }).submitted;
        const by_server = ui.textField(c, &self.server, .{ .placeholder = "Server (optional)", .width = .fill, .size = 12 }).submitted;
        const clicked = ui.button(c, "Search", .{ .variant = .primary, .size = 12, .focusable = true }).clicked;
        if (by_term or by_server or clicked) if (self.startSearch()) |request| {
            action = .{ .submit = request };
        };
    }
    if (self.listing.source == .public) self.viewListing(c, sys, data, &action);

    if (data.spaces.len > 0) {
        ui.text(c, "Your Spaces", .{ .size = sys.scaleFont(15), .weight = .semibold });
        const table = tableBox(c, sys);
        defer table.end();
        for (data.spaces, 0..) |space, index| {
            if (index > 0) design.hLine(c, tk.outline_variant);
            ui.key(c, c.print("space:{s}", .{space.id}));
            const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12);
            defer row.end();
            design.icon(c, .spaces, 14, tk.on_surface_variant);
            const col = ui.div(c).column().grow();
            ui.text(c, design.clip(space.title), .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
            col.end();
            if (ui.button(c, "Browse", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                action = .{ .open_space = space.id };
            }
        }
    }

    {
        const bar = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
        ui.text(c, c.print("Joined rooms ({d})", .{data.rooms.len}), .{ .size = sys.scaleFont(15), .weight = .semibold });
        self.filterField(c, compact);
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
            ui.key(c, room.id);
            const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12).hover(tk.surface_high);
            defer row.end();
            design.icon(c, if (room.encrypted) .lock else .tag, 14, if (room.encrypted) tk.success else tk.on_surface_variant);
            const col = ui.div(c).column().grow().gap(2);
            ui.text(c, design.clip(room.title), .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
            ui.text(c, room.id, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            col.end();
            if (!compact) design.statusChip(c, sys, if (room.encrypted) "Encrypted" else "Unencrypted", if (room.encrypted) .success else .neutral);
            if (ui.button(c, "Open", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                action = .{ .open_room = room.id };
            }
        }
        if (shown == 0) self.viewEmpty(c, sys, if (data.rooms.len == 0) "No joined rooms yet" else "No matching rooms");
    }
    return action;
}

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
    var shown: usize = 0;
    {
        const table = tableBox(c, sys);
        defer table.end();
        if (c.size.w >= design.space.compact_breakpoint) {
            const th = ui.div(c).row().wFull().px(14).py(7).itemsCenter().justifyBetween().bg(tk.surface);
            ui.text(c, "ROOM & TOPIC", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            ui.text(c, "STATUS", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            th.end();
            design.hLine(c, tk.outline_variant);
        }
        for (listing.rooms.items) |room| {
            // The hierarchy starts with the Space itself.
            if (listing.source == .space and std.mem.eql(u8, room.id, listing.space_id)) continue;
            const name = design.clip(room.name orelse room.alias orelse room.id);
            const topic = design.clip(room.topic orelse "");
            if (listing.source == .space and !self.matches(&.{ name, topic, room.alias orelse "" })) continue;
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            ui.key(c, c.print("dir:{s}", .{room.id}));
            const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12);
            defer row.end();
            design.icon(c, if (room.is_space) .spaces else if (room.encrypted) .lock else .tag, 14, tk.on_surface_variant);
            {
                const col = ui.div(c).column().grow().gap(2);
                defer col.end();
                const title_row = ui.div(c).row().itemsCenter().gap(6).wrapRows(2);
                ui.text(c, name, .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
                if (room.is_space) design.badge(c, "Space", tk.surface_high, tk.on_surface_variant, tk.outline_variant);
                if (room.encrypted) design.badge(c, "Encrypted", tk.surface_high, tk.success, tk.outline_variant);
                title_row.end();
                if (topic.len > 0) ui.text(c, topic, .{ .size = 12, .color = tk.on_surface_variant, .truncate = .ellipsis });
                if (room.alias) |alias| ui.text(c, design.clip(alias), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                ui.text(c, c.print("{d} members", .{room.members}), .{ .size = 11, .color = tk.on_surface_variant });
                if (self.answer(room.id)) |item| if (item.state == .failed) {
                    ui.text(c, c.print("Action failed: {s}", .{@tagName(item.state.failed)}), .{ .size = 11, .color = tk.info, .wrap = true });
                };
            }
            self.viewRoomAction(c, sys, data, room, action);
        }
        if (shown == 0 and listing.pending == null and listing.failure == null) {
            self.viewEmpty(c, sys, if (listing.next_batch != null) "No rooms on this page" else "No rooms to show");
        }
    }
    if (listing.pending != null) {
        ui.text(c, "Loading rooms…", .{ .size = 12, .color = tk.on_surface_variant });
    } else if (listing.failure) |kind| {
        ui.text(c, c.print("Could not load rooms: {s}", .{@tagName(kind)}), .{ .size = 12, .color = tk.info, .wrap = true });
        if (ui.button(c, "Retry", .{ .variant = .secondary, .size = 12, .focusable = true }).clicked) {
            action.* = .{ .submit = listing.request(listing.token) };
        }
    } else if (listing.next_batch) |next| {
        if (ui.button(c, "Load more", .{ .variant = .secondary, .size = 12, .focusable = true }).clicked) {
            listing.token = next;
            action.* = .{ .submit = listing.request(next) };
        }
    }
}

fn viewRoomAction(self: *SpaceOverview, c: *ui.Context, sys: design.System, data: Data, room: Room, action: *Action) void {
    const tk = sys.tokens;
    for (data.rooms) |joined| if (std.mem.eql(u8, joined.id, room.id)) {
        self.forget(room.id);
        if (ui.button(c, "Open", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) action.* = .{ .open_room = joined.id };
        return;
    };
    for (data.spaces) |joined| if (std.mem.eql(u8, joined.id, room.id)) {
        self.forget(room.id);
        if (ui.button(c, "Browse", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) action.* = .{ .open_space = joined.id };
        return;
    };
    const item = self.answer(room.id);
    const busy = item != null and item.?.state != .failed;
    const knock = room.join_rule == .knock or room.join_rule == .knock_restricted;
    if (knock and item != null and item.?.state == .done) {
        ui.text(c, "Request sent", .{ .size = 12, .color = tk.on_surface_variant });
        return;
    }
    switch (room.join_rule) {
        .public, .restricted, .knock, .knock_restricted => {
            const label = if (knock) "Request to join" else if (busy) "Joining…" else "Join";
            if (ui.button(c, label, .{ .variant = .primary, .size = 12, .disabled = busy, .focusable = true }).clicked) {
                const request: matrix.rooms.JoinRequest = .{ .room = room.id, .via = self.listing.via(room) };
                action.* = .{ .submit = if (knock) .{ .knock_room = request } else .{ .join_room = request } };
            }
        },
        .invite => ui.text(c, "Invite only", .{ .size = 12, .color = tk.on_surface_variant }),
        else => ui.text(c, "Private", .{ .size = 12, .color = tk.on_surface_variant }),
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

fn filterField(self: *SpaceOverview, c: *ui.Context, compact: bool) void {
    const wrap = ui.div(c).w(if (compact) c.size.w - 28 else 240);
    _ = ui.textField(c, &self.filter, .{ .placeholder = "Filter rooms...", .width = .fill, .size = 12 });
    wrap.end();
}

fn viewEmpty(self: *SpaceOverview, c: *ui.Context, sys: design.System, message: Text) void {
    const empty = ui.div(c).column().wFull().p(24).itemsCenter().gap(8);
    defer empty.end();
    ui.text(c, message, .{ .size = 13, .color = sys.tokens.on_surface_variant });
    if (self.filter.text().len > 0 and ui.button(c, "Clear filters", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
        self.filter.set("");
    }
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

/// A text field with its button. Returns the trimmed text once it is submitted and not empty.
fn inputRow(c: *ui.Context, buffer: *ui.TextBuffer, placeholder: Text, label: Text) ?Text {
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    const entered = ui.textField(c, buffer, .{ .placeholder = placeholder, .width = .fill, .size = 12 }).submitted;
    const clicked = ui.button(c, label, .{ .variant = .primary, .size = 12, .focusable = true }).clicked;
    if (!entered and !clicked) return null;
    const text = std.mem.trim(u8, buffer.text(), " \t\r\n");
    return if (text.len > 0) text else null;
}
