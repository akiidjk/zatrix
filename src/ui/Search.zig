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
};

pub const Output = union(enum) {
    none,
    close,
    /// Slices stay valid until the next search.
    open: Search.Hit,
};

query: ui.TextBuffer = .{},
all_rooms: bool = false,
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

/// Forgets the query, the results and the jump.
pub fn deinit(self: *View) void {
    self.endJump();
    self.query.deinit();
    self.arena.deinit();
    self.* = .{};
}

fn reset(self: *View, io: std.Io, worker: *Inbox.Worker) void {
    for ([_]?u64{ self.server.pending, self.history.pending }) |pending| {
        if (pending) |id| _ = worker.cancelAction(io, id);
    }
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

fn note(c: *ui.Context, color: ui.Color, text: Text) void {
    ui.text(c, text, .{ .size = 12, .color = color, .wrap = true });
}

pub fn view(self: *View, c: *ui.Context, sys: design.System, env: Env) Output {
    const tk = sys.tokens;
    var out: Output = .none;
    ui.key(c, "ws-search");
    const pane = ui.div(c).column().grow().hFull().p(16).gap(8);
    defer pane.end();
    {
        const heading = ui.div(c).row().wFull().itemsCenter().gap(8);
        ui.text(c, "Search messages", .{ .size = 14, .weight = .semibold });
        ui.spacer(c);
        if (design.link(c, "Close")) out = .close;
        heading.end();
    }
    if (!env.signed_in) {
        note(c, tk.on_surface_variant, "Sign in to search messages.");
        return out;
    }
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        const field = ui.textField(c, &self.query, .{ .placeholder = "Search messages...", .width = .fill, .size = sys.control });
        const clicked = ui.button(c, "Search", .{ .variant = .primary, .size = sys.control, .focusable = true }).clicked;
        bar.end();
        if (field.submitted or clicked) {
            self.submit(env);
            c.changed = true;
        }
    }
    {
        const scopes = ui.div(c).row().gap(4).itemsCenter();
        for ([_]bool{ false, true }) |all| {
            const label: Text = if (all) "All rooms" else "This room";
            if (design.filterPill(c, c.print("scope:{s}", .{label}), label, self.all_rooms == all, sys) and self.all_rooms != all) {
                // The term is sent only by a new Search, never by changing the scope.
                self.all_rooms = all;
                self.reset(env.io, env.worker);
                c.changed = true;
            }
        }
        scopes.end();
    }

    var any_encrypted = false;
    for (env.rooms) |room| any_encrypted = any_encrypted or room.encrypted;
    if (!self.all_rooms and env.room == null) {
        note(c, tk.on_surface_variant, "No room is open.");
    } else if (!self.all_rooms and isEncryptedIn(env)) {
        note(c, tk.on_surface_variant, if (Inbox.Crypto.enabled) "This room is encrypted. Only messages on this device are searched, and the term is not sent." else "This room is encrypted, and this build cannot search it.");
    } else {
        note(c, tk.on_surface_variant, "The search term is sent to your homeserver.");
        if (self.all_rooms and any_encrypted) note(c, tk.warning, if (Inbox.Crypto.enabled) "Encrypted rooms: only messages on this device." else "Encrypted rooms were not searched: this build has no encryption.");
    }
    if (self.undecryptable > 0) note(c, tk.warning, c.print("{d} messages could not be decrypted and were not searched.", .{self.undecryptable}));

    const pending = self.server.pending != null or self.history.pending != null;
    if (pending) note(c, tk.on_surface_variant, "Searching…");
    if (self.server.failure) |kind| {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        note(c, tk.@"error", c.print("Server search failed: {s}", .{@tagName(kind)}));
        if (design.link(c, "Retry")) self.run(env.worker, &self.server, .search_server);
        row.end();
    }
    if (self.history.failure) |kind| {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        note(c, tk.@"error", c.print("Search on this device failed: {s}", .{@tagName(kind)}));
        ui.key(c, "history-retry");
        if (design.link(c, "Retry")) self.run(env.worker, &self.history, .search_history);
        row.end();
    }

    const list = ui.div(c).column().wFull().grow().scrollY().gap(4);
    defer list.end();
    for (self.hits.items) |hit| {
        ui.key(c, c.print("hit:{s}:{s}", .{ hit.room_id, hit.event_id }));
        const row = ui.div(c).column().wFull().px(10).py(8).gap(4).rounded(sys.radius).bg(tk.surface_low).hover(tk.surface_high).control();
        const meta = ui.div(c).row().wFull().itemsCenter().gap(8);
        const room_name = for (env.rooms) |room| {
            if (std.mem.eql(u8, room.id, hit.room_id)) break room.title;
        } else hit.room_id;
        ui.text(c, design.clip(room_name), .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, design.clip(hit.sender), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.spacer(c);
        var date: [14]u8 = undefined;
        ui.text(c, Inbox.formatUtcDate(Inbox.utcDay(hit.timestamp_ms), &date), .{ .size = 11, .color = tk.on_surface_variant });
        meta.end();
        ui.text(c, hit.snippet, .{ .size = 13, .truncate = .ellipsis });
        row.end();
        if (row.clicked()) out = .{ .open = hit };
    }
    const more_server = self.server.next != null and self.server.pending == null and self.server.failure == null;
    const more_history = self.history.next != null and self.history.pending == null and self.history.failure == null;
    if (self.hits.items.len == 0 and self.searched and !pending and self.server.failure == null and self.history.failure == null) {
        note(c, tk.on_surface_variant, if (more_server or more_history) "No matches yet." else "No matching messages");
    }
    if (more_server) {
        if (design.link(c, "More results from server")) self.run(env.worker, &self.server, .search_server);
    }
    if (more_history) {
        if (design.link(c, "Search older messages")) self.run(env.worker, &self.history, .search_history);
    }
    return out;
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

/// Whether the timeline has to scroll to this message now.
pub fn wantsScroll(self: *const View, event_id: ?Text) bool {
    const jump = self.jump orelse return false;
    return !jump.done and std.mem.eql(u8, jump.event_id, event_id orelse return false);
}

pub fn isTarget(self: *const View, event_id: ?Text) bool {
    const jump = self.jump orelse return false;
    return std.mem.eql(u8, jump.event_id, event_id orelse return false);
}
