//! The message search screen, and the jump from a result into the timeline. Room names, senders and
//! snippets are untrusted text: they are only drawn as text.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const session_mod = @import("../session.zig");
const Search = @import("../client/Search.zig");
const Action = Inbox.Action;
const View = @This();
const Text = []const u8;

/// Requests of one jump that may ask the server for older history.
const max_backfills = 4;

/// Pages of one source of results. `next` is the request of the next or the failed page.
fn Source(comptime Request: type) type {
    return struct {
        pending: ?u64 = null,
        next: ?Request = null,
        failure: ?Action.Failure.Kind = null,
    };
}

const Jump = struct {
    room_id: []u8,
    event_id: []u8,
    backfills: usize = 0,
    /// The timeline scrolled to the message, which stays highlighted.
    done: bool = false,
};

pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    rooms: []const Inbox.Room,
    /// The open room, for the scope "This room".
    room: ?Inbox.Room,
    signed_in: bool,
    notice: ?Text = null,
};

pub const Output = union(enum) {
    none,
    close,
    /// Slices stay valid until the next search.
    open: Search.Hit,
};

query: ui.TextBuffer = .{},
all_rooms: bool = false,
sender_filter: ?[]u8 = null,
/// Holds the results and the requests for further pages. Wiped with them.
arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
hits: std.ArrayList(Search.Hit) = .empty,
server: Source(Search.Server) = .{},
history: Source(Search.History) = .{},
undecryptable: usize = 0,
searched: bool = false,
/// The focus before the screen opened.
restore_focus: u64 = 0,
jump: ?Jump = null,

pub fn open(self: *View, focus: u64) void {
    self.restore_focus = focus;
    self.query.focus();
}

/// Takes over a query for all rooms. It is sent only once the user searches.
pub fn prepare(self: *View, io: std.Io, worker: *Inbox.Worker, term: Text) void {
    self.reset(io, worker);
    self.all_rooms = true;
    self.query.set(term);
}

/// Forgets the query, the results and the jump.
pub fn deinit(self: *View) void {
    self.endJump();
    self.clearSenderFilter();
    self.query.deinit();
    self.arena.deinit();
    self.* = .{};
}

fn clearSenderFilter(self: *View) void {
    if (self.sender_filter) |s| std.heap.c_allocator.free(s);
    self.sender_filter = null;
}

fn setSenderFilter(self: *View, sender: ?Text) void {
    self.clearSenderFilter();
    if (sender) |s| {
        self.sender_filter = std.heap.c_allocator.dupe(u8, s) catch null;
    }
}

fn reset(self: *View, io: std.Io, worker: *Inbox.Worker) void {
    for ([_]?u64{ self.server.pending, self.history.pending }) |pending| {
        if (pending) |id| _ = worker.cancelAction(io, id);
    }
    self.clearSenderFilter();
    _ = self.arena.reset(.free_all);
    self.hits = .empty;
    self.server = .{};
    self.history = .{};
    self.undecryptable = 0;
    self.searched = false;
}

fn isEncryptedIn(env: Env) bool {
    return if (env.room) |room| room.encrypted else false;
}

fn submit(self: *View, env: Env) void {
    self.reset(env.io, env.worker);
    const a = self.arena.allocator();
    const term = a.dupe(u8, std.mem.trim(u8, self.query.text(), " \t")) catch return;
    if (term.len == 0 or !env.signed_in) return;
    var encrypted: std.ArrayList(Text) = .empty;
    if (self.all_rooms) {
        self.server.next = .{ .term = term };
        for (env.rooms) |room| if (room.encrypted) encrypted.append(a, a.dupe(u8, room.id) catch return) catch return;
    } else {
        const room = env.room orelse return;
        const id = a.dupe(u8, room.id) catch return;
        if (room.encrypted) encrypted.append(a, id) catch return else self.server.next = .{ .term = term, .room_id = id };
    }
    if (encrypted.items.len > 0 and Inbox.Crypto.enabled) self.history.next = .{ .term = term, .rooms = encrypted.items };
    self.searched = self.server.next != null or self.history.next != null;
    self.run(env.worker, &self.server, .search_server);
    self.run(env.worker, &self.history, .search_history);
}

fn run(_: *View, worker: *Inbox.Worker, source: anytype, comptime tag: std.meta.Tag(Action.Request)) void {
    const next = source.next orelse return;
    source.failure = null;
    source.pending = worker.submit(@unionInit(Action.Request, @tagName(tag), next));
    if (source.pending == null) source.failure = .internal;
}

/// Takes a search action of the worker. False if it is another kind of action.
pub fn complete(self: *View, action: *const Action) bool {
    const outcome = action.outcome.?;
    switch (action.request) {
        .search_server => |request| {
            // A late answer of an older query.
            if (self.server.pending != action.id) return true;
            self.server.pending = null;
            if (outcome != .search_page) {
                self.server.failure = if (outcome == .failed) outcome.failed.kind else .internal;
                return true;
            }
            self.add(outcome.search_page.hits);
            self.server.next = null;
            if (outcome.search_page.next_batch) |token| {
                self.server.next = Action.clone(self.arena.allocator(), Search.Server{ .term = request.term, .room_id = request.room_id, .next_batch = token }) catch null;
            }
        },
        .search_history => {
            if (self.history.pending != action.id) return true;
            self.history.pending = null;
            if (outcome != .history_page) {
                self.history.failure = if (outcome == .failed) outcome.failed.kind else .internal;
                return true;
            }
            self.add(outcome.history_page.hits);
            self.undecryptable += outcome.history_page.undecryptable;
            self.history.next = Action.clone(self.arena.allocator(), outcome.history_page.next) catch null;
        },
        else => return false,
    }
    return true;
}

fn add(self: *View, hits: []const Search.Hit) void {
    const a = self.arena.allocator();
    for (hits) |hit| {
        for (self.hits.items) |known| {
            if (std.mem.eql(u8, known.event_id, hit.event_id) and std.mem.eql(u8, known.room_id, hit.room_id)) break;
        } else self.hits.append(a, Action.clone(a, hit) catch return) catch return;
    }
    std.mem.sort(Search.Hit, self.hits.items, {}, struct {
        fn newer(_: void, x: Search.Hit, y: Search.Hit) bool {
            return x.timestamp_ms > y.timestamp_ms;
        }
    }.newer);
}

fn note(c: *ui.Context, sys: design.System, color: ui.Color, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = color, .wrap = true });
}

fn shows(self: *const View, env: Env, hit: Search.Hit) bool {
    if (self.sender_filter) |sender| if (!std.mem.eql(u8, hit.sender, sender)) return false;
    return !Inbox.Ignored.has(env.worker.rooms.ignored, hit.sender);
}

fn senderInitial(sender: Text) Text {
    if (sender.len == 0) return "?";
    const start: usize = if (sender.len > 1 and sender[0] == '@') 1 else 0;
    const len = std.unicode.utf8ByteSequenceLength(sender[start]) catch return "?";
    return sender[start..@min(sender.len, start + len)];
}

pub fn view(self: *View, c: *ui.Context, sys: design.System, env: Env) Output {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    const wide = c.size.w >= 1120;
    var out: Output = .none;
    ui.key(c, "ws-search");
    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    var visible_count: usize = 0;
    for (self.hits.items) |hit| {
        if (!self.shows(env, hit)) continue;
        visible_count += 1;
    }

    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (design.backButton(c, sys, "search-back", compact, sys.t("Back"))) out = .close;
        design.icon(c, .search, 16, tk.on_surface_variant);
        ui.text(c, sys.t("Search messages"), .{ .size = sys.size(.message), .weight = .semibold, .truncate = .ellipsis });
        if (!compact) design.kbdTag(c, sys, sys.keys("F"));
        ui.spacer(c);
        const pending = self.server.pending != null or self.history.pending != null;
        if (self.searched and !pending) {
            ui.text(c, sys.count(c, visible_count, "1 result", "{d} results"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    if (!env.signed_in) {
        const pad = ui.div(c).column().wFull().p(20);
        note(c, sys, tk.on_surface_variant, sys.t("Sign in to search messages."));
        pad.end();
        return out;
    }

    const body = ui.div(c).row().wFull().grow();
    defer body.end();

    if (wide) {
        const sb = ui.div(c).column().w(230).hFull().bg(tk.surface_low).p(12).gap(14);
        {
            const sec = ui.div(c).column().wFull().gap(6);
            ui.text(c, sys.t("Search in"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            for ([_]bool{ false, true }) |all| {
                const label: Text = if (all) sys.t("All rooms") else sys.t("This room");
                const active = self.all_rooms == all;
                ui.key(c, c.print("scope-sb:{s}", .{label}));
                var btn = ui.div(c).column().wFull().px(10).py(8).gap(2).rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).hover(tk.surface_high).control();
                if (active) btn = btn.border(tk.outline_variant).borderW(1);
                ui.text(c, label, .{ .size = sys.size(.label), .weight = if (active) .semibold else .medium, .color = if (active) sys.theme.text else tk.on_surface_variant });
                if (!all) if (env.room) |r| {
                    ui.text(c, design.clip(r.title), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                };
                btn.end();
                ui.access.describe(c, btn.index, .{ .role = .button, .label = label, .selected = active });
                if (c.interact(btn.index, .{ .focusable = true }).clicked and self.all_rooms != all) {
                    // The term is sent only by a new Search, never by changing the scope.
                    self.all_rooms = all;
                    self.reset(env.io, env.worker);
                    c.changed = true;
                }
            }
            sec.end();
        }
        design.hLine(c, tk.outline_variant);
        self.viewSenderFilters(c, sys, env, true);
        ui.spacer(c);
        design.hLine(c, tk.outline_variant);
        ui.text(c, sys.count(c, env.rooms.len, "1 joined room", "{d} joined rooms"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        sb.end();
        design.vLine(c, tk.outline_variant);
    }

    const pane = ui.div(c).column().grow().hFull().p(if (compact) 12 else 18).gap(10);
    defer pane.end();

    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        const field = ui.textField(c, &self.query, .{ .placeholder = sys.t("Search messages…"), .width = .fill, .size = sys.control });
        const clicked = ui.button(c, sys.t("Search"), .{ .variant = .primary, .size = sys.control, .focusable = true }).clicked;
        bar.end();
        if (field.submitted or clicked) {
            self.submit(env);
            c.changed = true;
        }
    }

    // Without room for the sidebar
    if (!wide) {
        const scopes = ui.div(c).row().wFull().gap(6).itemsCenter().wrapRows(4);
        var scope: usize = @intFromBool(self.all_rooms);
        if (design.segmented(c, sys, &.{ sys.t("This room"), sys.t("All rooms") }, &scope)) {
            // The term is sent only by a new Search, never by changing the scope.
            self.all_rooms = scope == 1;
            self.reset(env.io, env.worker);
        }
        if (!self.all_rooms) if (env.room) |r| {
            ui.text(c, design.clip(r.title), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
        };
        scopes.end();
        self.viewSenderFilters(c, sys, env, false);
    }

    // Privacy & encryption disclosure strip
    {
        var any_encrypted = false;
        for (env.rooms) |room| any_encrypted = any_encrypted or room.encrypted;
        const info_box = ui.div(c).column().wFull().px(10).py(7).gap(3).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
        if (!self.all_rooms and env.room == null) {
            note(c, sys, tk.on_surface_variant, sys.t("No room is open."));
        } else if (!self.all_rooms and isEncryptedIn(env)) {
            note(c, sys, tk.on_surface_variant, if (Inbox.Crypto.enabled) sys.t("This room is encrypted. Only messages on this device are searched, and the term is not sent.") else sys.t("This room is encrypted, and this build cannot search it."));
        } else {
            note(c, sys, tk.on_surface_variant, sys.t("The search term is sent to your homeserver."));
            if (self.all_rooms and any_encrypted) note(c, sys, tk.warning, if (Inbox.Crypto.enabled) sys.t("Encrypted rooms: only messages on this device.") else sys.t("Encrypted rooms were not searched: this build has no encryption."));
        }
        if (self.undecryptable > 0) note(c, sys, tk.warning, sys.fmt(c, "{d} messages could not be decrypted and were not searched.", .{self.undecryptable}));
        info_box.end();
    }

    if (env.notice) |text| note(c, sys, tk.warning, text);
    const pending = self.server.pending != null or self.history.pending != null;
    if (pending) note(c, sys, tk.on_surface_variant, sys.t("Searching…"));
    if (self.server.failure) |kind| {
        const row = ui.div(c).row().wFull().px(10).py(7).itemsCenter().gap(8).rounded(sys.radius).bg(tk.error_container).border(tk.@"error").borderW(1);
        note(c, sys, tk.on_error_container, sys.fmt(c, "Server search failed: {s}", .{sys.tr(kind.text())}));
        ui.spacer(c);
        if (design.link(c, sys, sys.t("Retry"))) self.run(env.worker, &self.server, .search_server);
        row.end();
    }
    if (self.history.failure) |kind| {
        const row = ui.div(c).row().wFull().px(10).py(7).itemsCenter().gap(8).rounded(sys.radius).bg(tk.error_container).border(tk.@"error").borderW(1);
        note(c, sys, tk.on_error_container, sys.fmt(c, "Search on this device failed: {s}", .{sys.tr(kind.text())}));
        ui.spacer(c);
        ui.key(c, "history-retry");
        if (design.link(c, sys, sys.t("Retry"))) self.run(env.worker, &self.history, .search_history);
        row.end();
    }

    const list = ui.div(c).column().wFull().grow().scrollY().gap(8);
    defer list.end();
    for (self.hits.items) |hit| {
        if (!self.shows(env, hit)) continue;
        ui.key(c, c.print("hit:{s}:{s}", .{ hit.room_id, hit.event_id }));
        const name = design.personName(c, membersOf(env, hit.room_id), hit.sender);
        const card = ui.div(c).row().wFull().p(12).gap(12).itemsCenter().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).hover(tk.surface_high).control();
        {
            const av = ui.div(c).size(30, 30).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
            const url = for (env.rooms) |room| {
                if (std.mem.eql(u8, room.id, hit.room_id)) break room.avatars.get(hit.sender);
            } else null;
            const has_picture = if (sys.pictures) |pictures| pictures.picture(c, av, url, 30, sys.radius) else false;
            if (!has_picture) ui.text(c, senderInitial(name), .{ .size = 11, .weight = .bold });
            av.end();
        }
        {
            const col = ui.div(c).column().grow().gap(4);
            const meta = ui.div(c).row().wFull().itemsCenter().gap(6).wrapRows(2);
            const room_name = for (env.rooms) |room| {
                if (std.mem.eql(u8, room.id, hit.room_id)) break room.title;
            } else hit.room_id;
            ui.text(c, name, .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
            design.badge(c, sys, design.clip(room_name), tk.surface, tk.on_surface_variant, tk.outline_variant);
            ui.text(c, sys.dayText(c, sys.chat.clock.day(hit.timestamp_ms)), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
            meta.end();
            ui.text(c, hit.snippet, .{ .size = sys.size(.body), .wrap = true });
            col.end();
        }
        const jump_clicked = !compact and ui.button(c, sys.t("Jump to message"), .{ .variant = .secondary, .size = sys.size(.caption), .focusable = true }).clicked;
        card.end();
        if (card.clicked() or jump_clicked) out = .{ .open = hit };
    }
    const more_server = self.server.next != null and self.server.pending == null and self.server.failure == null;
    const more_history = self.history.next != null and self.history.pending == null and self.history.failure == null;
    if (visible_count == 0 and self.searched and !pending and self.server.failure == null and self.history.failure == null) {
        const empty = ui.div(c).column().wFull().p(24).itemsCenter().gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
        design.icon(c, .search, 22, tk.on_surface_variant);
        ui.text(c, if (self.sender_filter != null) sys.t("No matches for this sender.") else if (more_server or more_history) sys.t("No matches yet.") else sys.t("No matching messages"), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
        if (self.sender_filter != null and ui.button(c, sys.t("Show all senders"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
            self.clearSenderFilter();
            c.changed = true;
        }
        empty.end();
    }
    if (more_server or more_history) {
        const foot = ui.div(c).row().wFull().gap(12).pt(4);
        if (more_server) {
            if (design.link(c, sys, sys.t("More results from server"))) self.run(env.worker, &self.server, .search_server);
        }
        if (more_history) {
            if (design.link(c, sys, sys.t("Search older messages"))) self.run(env.worker, &self.history, .search_history);
        }
        foot.end();
    }
    return out;
}

fn membersOf(env: Env, room_id: Text) []const Inbox.RoomMember {
    return for (env.rooms) |room| {
        if (std.mem.eql(u8, room.id, room_id)) break room.members;
    } else &.{};
}

fn viewSenderFilters(self: *View, c: *ui.Context, sys: design.System, env: Env, vertical: bool) void {
    if (self.hits.items.len == 0) return;
    const tk = sys.tokens;
    var unique_buf: [8]Inbox.RoomMember = undefined;
    var unique_len: usize = 0;
    outer: for (self.hits.items) |hit| {
        if (Inbox.Ignored.has(env.worker.rooms.ignored, hit.sender)) continue;
        for (unique_buf[0..unique_len]) |seen| if (std.mem.eql(u8, seen.user_id, hit.sender)) continue :outer;
        if (unique_len < unique_buf.len) {
            unique_buf[unique_len] = .{ .user_id = hit.sender, .display_name = Inbox.nameOf(membersOf(env, hit.room_id), hit.sender) };
            unique_len += 1;
        }
    }
    if (unique_len <= 1 and self.sender_filter == null) return;
    const wrap = if (vertical) ui.div(c).column().wFull().gap(6) else ui.div(c).row().wFull().gap(4).itemsCenter().wrapRows(4);
    defer wrap.end();
    ui.text(c, if (vertical) sys.t("Sender") else sys.t("Sender:"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
    if (design.listPill(c, sys, sys.t("Anyone"), self.sender_filter == null)) {
        self.clearSenderFilter();
        c.changed = true;
    }
    for (unique_buf[0..unique_len]) |person| {
        const sender = person.user_id;
        const active = if (self.sender_filter) |sf| std.mem.eql(u8, sf, sender) else false;
        if (design.listPill(c, sys, design.personName(c, unique_buf[0..unique_len], sender), active)) {
            self.setSenderFilter(if (active) null else sender);
            c.changed = true;
        }
    }
}

/// Starts to look for a message. `timeline` calls then scroll to it.
pub fn startJump(self: *View, room_id: Text, event_id: Text) void {
    self.endJump();
    const gpa = std.heap.c_allocator;
    const room = gpa.dupe(u8, room_id) catch return;
    const event = gpa.dupe(u8, event_id) catch return gpa.free(room);
    self.jump = .{ .room_id = room, .event_id = event };
}

pub fn endJump(self: *View) void {
    if (self.jump) |jump| {
        std.heap.c_allocator.free(jump.room_id);
        std.heap.c_allocator.free(jump.event_id);
    }
    self.jump = null;
}

pub const Step = union(enum) {
    /// Nothing to do, or history is on its way.
    wait,
    /// The message is in a thread, whose root is shown instead.
    open_thread: Text,
    too_old,
};

pub const Timeline = struct {
    room_id: Text,
    reader: *Inbox.Reader,
    worker: *Inbox.Worker,
    /// The backfill of the workspace, so that only one runs.
    backfill: *?u64,
};

/// Loads cached history, then asks the server for a bounded number of older pages, until the message
/// of the jump is loaded.
pub fn step(self: *View, timeline: Timeline) Step {
    const jump = if (self.jump) |*jump| jump else return .wait;
    if (!std.mem.eql(u8, jump.room_id, timeline.room_id)) {
        self.endJump();
        return .wait;
    }
    const reader = timeline.reader;
    if (jump.done or reader.job != null or reader.dirty or timeline.backfill.* != null) return .wait;
    for (reader.messages.items) |m| {
        if (!std.mem.eql(u8, m.event_id orelse continue, jump.event_id)) continue;
        const root = m.thread_root_id orelse return .wait;
        for (reader.messages.items) |candidate| {
            if (!std.mem.eql(u8, candidate.event_id orelse continue, root)) continue;
            const copy = std.heap.c_allocator.dupe(u8, root) catch return .wait;
            std.heap.c_allocator.free(jump.event_id);
            jump.event_id = copy;
            return .{ .open_thread = copy };
        }
        return .wait;
    }
    if (!reader.failed) {
        if (reader.loadTowards()) return .wait;
        if (reader.has_server_gap and !timeline.worker.offline and jump.backfills < max_backfills) {
            jump.backfills += 1;
            timeline.backfill.* = timeline.worker.backfillRoom(timeline.room_id);
            if (timeline.backfill.* != null) return .wait;
        }
    }
    self.endJump();
    return .too_old;
}

/// The message of a search result is still being loaded.
pub fn isJumping(self: *const View) bool {
    return if (self.jump) |jump| !jump.done else false;
}

pub fn isTarget(self: *const View, event_id: ?Text) bool {
    const jump = self.jump orelse return false;
    return std.mem.eql(u8, jump.event_id, event_id orelse return false);
}
