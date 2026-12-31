//! Reply, edit, react, delete and thread actions on messages, and the composer mode they set.
//! A request shows as done at once (`project`), until a sync delivers the result or it fails.
const std = @import("std");
const i18n = @import("../i18n.zig");
const nanoui = @import("nanoui");
const matrix = @import("matrix");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Mentions = @import("Mentions.zig");
const Inbox = @import("../Inbox.zig");
const ContextMenu = @import("ContextMenu.zig");
const Echoes = @import("Echoes.zig");
const ImageCache = @import("ImageCache.zig");
const session_mod = @import("../session.zig");
const Relations = Inbox.Action.Relations;
const Emoji = @import("Emoji.zig");
const MessageText = @import("MessageText.zig");
const Markdown = @import("../client/Markdown.zig");
const EmojiPicker = @import("EmojiPicker.zig");
const MessageActions = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// What the current frame shows. Set before any other function of a frame is called.
pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    room: Text,
    me: Text,
    /// False where nothing can be sent. A redaction carries no content, so it stays possible.
    can_send: bool,
    /// Whether the room may let the account delete messages of others.
    can_redact_others: bool = false,
    /// Whether the room may let the account pin messages.
    can_pin: bool = false,
    pinned: []const Text = &.{},
    members: []const Inbox.RoomMember = &.{},
    people: Mentions.People = .{},
    avatars: ?*@import("Avatars.zig") = null,
    /// Custom emojis, those that win first.
    packs: [3][]const Inbox.Emotes.Pack = @splat(&.{}),
    messages: []const Inbox.Message,
    /// `messages` as the user sees them, after `project`.
    shown: []const Inbox.Message = &.{},
    /// The thread that the panel shows, which has its failed messages.
    open_root: ?Text = null,
    /// Root of the thread panel that is being drawn. Null for the room timeline.
    panel_root: ?Text = null,
    /// Without room for the thread panel, the room composer writes in threads.
    compact: bool,
    /// Scopes text fields, so no undo history crosses sessions, rooms or targets.
    generation: u64,
    seen_edit_ids: *std.AutoHashMapUnmanaged(u64, void),
};

const Mode = union(enum) {
    none,
    reply: struct { to: Relations.Target, preview: Text, root: ?Text },
    edit: struct { edit: Relations.Kind.Edit, original: Text },
    thread: Text,
};

/// One request that is on its way, failed, or not yet visible in the synced messages.
const Op = struct {
    id: u64,
    kind: Kind,
    room: []u8,
    /// The event replied to, edited, annotated or redacted, or the thread root.
    target: []u8,
    /// Reaction key.
    key: []u8,
    /// The text of a reply, an edit or a thread message, or the chosen answers of a vote as JSON.
    body: []u8,
    /// The thread that the text belongs to.
    root: ?[]u8 = null,
    transaction_id: [32]u8,
    at_ms: u64,
    /// Set once the server has it.
    event_id: ?[]u8 = null,
    /// When the server had it, to forget it if the sync never shows it.
    sent_at_ms: u64 = 0,
    /// The user changed their mind about a reaction while it was on its way.
    undo: bool = false,
    asked_again: bool = false,
    /// It takes back a change that the sync may not have shown yet, so a sync proves nothing.
    flipped: bool = false,
    state: enum { sending, sent, failed } = .sending,
    failure: Inbox.Action.Failure.Kind = .internal,
    action: ?Inbox.Action = null,

    const Kind = enum { reply, edit, thread, reaction, unreact, redact, vote };

    /// It adds a row to the timeline, which shows its failure.
    fn isMessage(self: Op) bool {
        return self.kind == .reply or self.kind == .thread;
    }

    fn isReaction(self: Op) bool {
        return self.kind == .reaction or self.kind == .unreact;
    }

    fn label(self: Op) Text {
        return switch (self.kind) {
            .reply => i18n.mark("send reply"),
            .edit => i18n.mark("save edit"),
            .thread => i18n.mark("send to thread"),
            .reaction => i18n.mark("add reaction"),
            .unreact => i18n.mark("remove reaction"),
            .redact => i18n.mark("delete message"),
            .vote => i18n.mark("save your vote"),
        };
    }

    fn deinit(self: *Op) void {
        gpa.free(self.room);
        gpa.free(self.target);
        gpa.free(self.key);
        std.crypto.secureZero(u8, self.body);
        gpa.free(self.body);
        if (self.root) |root| gpa.free(root);
        if (self.event_id) |id| gpa.free(id);
        if (self.action) |*action| action.deinit();
    }
};

const MenuPage = enum { actions, react, delete };

pub const Pane = enum { room, thread };

pub const Wish = enum { source, report, edit_poll, end_poll, update_share, stop_share, open_picture, save_media };

pub const Sticker = struct {
    arena: std.heap.ArenaAllocator,
    /// Where it was chosen. It goes to no other room.
    room: Text,
    image: Inbox.Emotes.Image,

    pub fn deinit(self: *Sticker) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Forward = struct {
    body: []u8,
    /// The message came encrypted.
    encrypted: bool,
};

env: ?Env = null,
/// Owns the strings of `mode` and `panel_root`.
arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
mode: Mode = .none,
/// Thread panel whose composer has the mode. Null for the room composer.
panel_root: ?Text = null,
edit_buffer: ui.TextBuffer = .{},
mentions: Mentions = .{},
/// Message whose menu is open.
menu: ?[]u8 = null,
menu_in_panel: bool = false,
/// The address in that message that the menu is about.
menu_link: ?[]u8 = null,
menu_page: MenuPage = .actions,
/// What the menu or the picker opened from.
menu_at: ui.Rect = .{},
/// What had the focus before, for Escape to give it back.
menu_focus: u64 = 0,
picker: EmojiPicker = .{},
/// The picker was asked for the page that makes packs.
wants_packs: ?EmojiPicker.Tab = null,
/// The composer that the picker writes in, if it is open for one.
picker_for: ?Pane = null,
/// The emoji on its way there.
insert: ?struct { pane: Pane, text: []u8 } = null,
/// Set for the owner to send this sticker to the room.
sticker: ?Sticker = null,
ops: std.ArrayList(Op) = .empty,
/// Text of a message to forward, for the owner to ask for the room.
forward: ?Forward = null,
/// Set for the owner to show this thread.
open_thread: ?[]u8 = null,
/// Set for the owner to open a dialog about this message.
wants: ?struct { kind: Wish, event_id: []u8 } = null,
/// The spoilers that the user opened.
revealed: MessageText.Revealed = .empty,
/// Set for the owner to show the card of this user.
open_user: ?[]u8 = null,
/// Their menu instead, at this place.
open_user_at: ?ui.Rect = null,
focus_composer: bool = false,
notice: ?Text = null,

pub fn deinit(self: *MessageActions) void {
    self.cancel();
    self.closeMenu();
    self.endForward();
    for (self.ops.items) |*op| op.deinit();
    self.ops.deinit(gpa);
    if (self.open_thread) |root| gpa.free(root);
    if (self.open_user) |user| gpa.free(user);
    if (self.wants) |wanted| gpa.free(wanted.event_id);
    self.revealed.deinit(gpa);
    self.arena.deinit();
    self.edit_buffer.deinit();
    self.picker.deinit();
    if (self.insert) |insert| gpa.free(insert.text);
    if (self.sticker) |*sticker| sticker.deinit();
}

/// Leaves the composer mode. Room drafts are untouched, so the one of the room is back.
pub fn cancel(self: *MessageActions) void {
    self.mode = .none;
    self.panel_root = null;
    self.focus_composer = false;
    self.edit_buffer.set("");
    _ = self.arena.reset(.free_all);
}

pub fn roomChanged(self: *MessageActions) void {
    self.cancel();
    self.closeMenu();
    // What was chosen for the old room is not for the next one.
    if (self.insert) |insert| gpa.free(insert.text);
    self.insert = null;
    if (self.sticker) |*sticker| sticker.deinit();
    self.sticker = null;
    self.revealed.clearRetainingCapacity();
    self.notice = null;
}

pub fn ask(self: *MessageActions, kind: Wish, m: Inbox.Message) void {
    if (self.wants) |old| gpa.free(old.event_id);
    self.wants = null;
    self.wants = .{ .kind = kind, .event_id = gpa.dupe(u8, m.event_id orelse return) catch return };
}

/// Sends the own vote in an open poll. No answer takes it back.
pub fn vote(self: *MessageActions, m: Inbox.Message, selections: []const Text) void {
    const event_id = m.event_id.?;
    const body = std.json.Stringify.valueAlloc(gpa, selections, .{}) catch return;
    defer gpa.free(body);
    _ = self.send(.vote, event_id, "", .{ .poll_response = .{ .event_id = event_id, .selections = selections, .unstable = m.poll.?.unstable } }, body);
}

/// Closes the innermost layer. False if there was none.
pub fn escape(self: *MessageActions, c: *ui.Context) bool {
    if (self.mentions.escape()) return true;
    if (self.isFloating()) {
        self.closeMenu();
        c.focus = self.menu_focus;
        c.changed = true;
    } else if (self.mode != .none) self.cancel() else return false;
    return true;
}

/// Follows the synced messages of `env.room`. Returns in how many milliseconds it has to run again even if
/// nothing changes.
pub fn update(self: *MessageActions) ?u64 {
    const env = self.env.?;
    self.picker.sync(env.worker.rooms.recent_emoji);
    const target: ?Text = switch (self.mode) {
        .none => null,
        .reply => |reply| reply.to.event_id,
        .edit => |edit| edit.edit.event_id,
        .thread => |root| root,
    };
    if (target) |id| if (find(env.messages, id)) |m| if (m.redacted) {
        self.cancel();
        self.notice = i18n.mark("The message was deleted.");
    };
    const now = Echoes.nowMs(env.io);
    // The sync shows only the last of several edits or votes.
    for (self.ops.items, 0..) |op, index| {
        if ((op.kind != .edit and op.kind != .vote) or op.state == .sending or !std.mem.eql(u8, op.room, env.room) or !visible(env.messages, op)) continue;
        for (self.ops.items[0..index]) |*older| {
            if (older.kind == op.kind and std.mem.eql(u8, older.target, op.target) and std.mem.eql(u8, older.room, op.room)) older.sent_at_ms = 0;
        }
    }
    var next: ?u64 = null;
    var index: usize = 0;
    while (index < self.ops.items.len) {
        const op = self.ops.items[index];
        const here = std.mem.eql(u8, op.room, env.room);
        const shown = here and op.state == .sent and op.isMessage() and visible(env.messages, op);
        // The server can have it although its response was lost.
        const arrived = here and op.state != .sending and !op.flipped and
            (if (op.isMessage()) delivered(env.messages, op) else visible(env.messages, op));
        // A later change can hide the result, for example another edit from elsewhere.
        const stale = op.state == .sent and now -| op.sent_at_ms > stale_ms;
        if (shown or arrived or stale) {
            self.remove(index);
            continue;
        }
        index += 1;
        if (op.state == .sent) next = @min(next orelse stale_ms, op.sent_at_ms +| stale_ms -| now) + 1;
    }
    return next;
}

const stale_ms = 60_000;

fn delivered(messages: []const Inbox.Message, op: Op) bool {
    return for (messages) |m| {
        if (std.mem.eql(u8, m.transaction_id orelse continue, &op.transaction_id)) break true;
    } else false;
}

/// Whether the synced messages show the result of `op`.
fn visible(messages: []const Inbox.Message, op: Op) bool {
    if (op.isMessage()) return for (messages) |m| {
        if (std.mem.eql(u8, m.event_id orelse continue, op.event_id orelse return true)) break true;
    } else false;
    const m = find(messages, op.target) orelse return false;
    return switch (op.kind) {
        .reaction => reacted(m, op.key),
        .unreact => !reacted(m, op.key),
        .redact => m.redacted,
        .edit => m.redacted or (m.edited and std.mem.eql(u8, m.body, op.body)),
        // Nobody can vote once it ended.
        .vote => voted: {
            const poll = m.poll orelse break :voted true;
            if (poll.ended) break :voted true;
            const chosen = std.json.parseFromSlice([]const Text, gpa, op.body, .{}) catch break :voted false;
            defer chosen.deinit();
            break :voted Inbox.Polls.isVote(poll, chosen.value);
        },
        .reply, .thread => unreachable,
    };
}

/// The synced messages of `env.room` with the requests that they do not show yet.
pub fn project(self: *const MessageActions, a: std.mem.Allocator) []const Inbox.Message {
    const env = self.env.?;
    const raw = env.messages;
    var list: std.ArrayList(Inbox.Message) = .empty;
    for (self.ops.items) |op| {
        if (!std.mem.eql(u8, op.room, env.room) or (op.state == .failed and !op.isMessage())) continue;
        if (list.items.len == 0) list.appendSlice(a, raw) catch return raw;
        if (op.isMessage()) {
            self.addMessage(a, &list, op) catch return raw;
            continue;
        }
        const m = for (list.items) |*m| {
            if (std.mem.eql(u8, m.event_id orelse continue, op.target)) break m;
        } else continue;
        switch (op.kind) {
            .reaction, .unreact => m.reactions = withReaction(a, m.reactions, op.key, (op.kind == .reaction) != op.undo) catch return raw,
            .edit => {
                m.body = a.dupe(u8, op.body) catch return raw;
                m.edited = true;
                m.literal = false;
                m.rich = if (htmlOf(env, a, m.body, .{ .thread = .{ .root = "", .latest = "" } })) |html| Inbox.RichText.parse(a, html, m.body) catch return raw else &.{};
            },
            .vote => if (m.poll) |poll| if (!poll.ended) {
                const chosen = std.json.parseFromSliceLeaky([]const Text, a, op.body, .{ .allocate = .alloc_always }) catch return raw;
                m.poll = Inbox.Polls.withVote(a, poll, chosen) catch return raw;
            },
            .redact => m.* = .{
                .sender = m.sender,
                .body = i18n.mark("Message deleted"),
                .time = m.time,
                .timestamp_ms = m.timestamp_ms,
                .position = m.position,
                .event_id = m.event_id,
                .transaction_id = m.transaction_id,
                .redacted = true,
                .thread_root_id = m.thread_root_id,
                .thread_reply_count = m.thread_reply_count,
                .covers = m.covers,
            },
            .reply, .thread => unreachable,
        }
    }
    return if (list.items.len == 0) raw else list.items;
}

fn addMessage(self: *const MessageActions, a: std.mem.Allocator, list: *std.ArrayList(Inbox.Message), op: Op) !void {
    const env = self.env.?;
    if (delivered(env.messages, op) or (op.event_id != null and visible(env.messages, op))) return;
    if (op.root) |root| for (list.items) |*m| {
        if (std.mem.eql(u8, m.event_id orelse continue, root)) m.thread_reply_count += 1;
    };
    const quoted = if (op.kind == .reply) find(list.items, op.target) else null;
    const html = htmlOf(env, a, op.body, .{ .thread = .{ .root = "", .latest = "" } });
    try list.append(a, .{
        .sender = env.me,
        .body = try a.dupe(u8, op.body),
        .rich = if (html) |text| try Inbox.RichText.parse(a, text, op.body) else &.{},
        .time = Echoes.clock(a, op.at_ms),
        .timestamp_ms = op.at_ms,
        .delivery = switch (op.state) {
            .sending => .pending,
            .sent => .sent,
            .failed => .failed,
        },
        .transaction_id = try a.dupe(u8, &op.transaction_id),
        .reply_to = if (op.kind == .reply) .{
            .event_id = try a.dupe(u8, op.target),
            .sender = if (quoted) |m| m.sender else null,
            .body = if (quoted) |m| m.preview(a) else null,
        } else null,
        .thread_root_id = if (op.root) |root| try a.dupe(u8, root) else null,
    });
}

fn withReaction(a: std.mem.Allocator, old: []const Inbox.Reaction, key: Text, add: bool) ![]const Inbox.Reaction {
    var list: std.ArrayList(Inbox.Reaction) = .empty;
    var found = false;
    for (old) |r| {
        var next = r;
        if (std.mem.eql(u8, r.key, key)) {
            found = true;
            if (add != r.reacted_by_me) {
                if (add) next.count += 1 else next.count -|= 1;
                next.reacted_by_me = add;
            }
            if (next.count == 0) continue;
        }
        try list.append(a, next);
    }
    if (add and !found) try list.append(a, .{ .key = try a.dupe(u8, key), .count = 1, .reacted_by_me = true });
    return list.items;
}

/// Takes a completed relation or redaction. True if the action is kept for Retry and must not be
/// freed.
pub fn complete(self: *MessageActions, io: std.Io, worker: *Inbox.Worker, action: Inbox.Action) bool {
    const index = for (self.ops.items, 0..) |op, index| {
        if (op.id == action.id) break index;
    } else return false;
    const op = &self.ops.items[index];
    const outcome = action.outcome.?;
    if (outcome == .failed) {
        if (op.undo) {
            // The server can have it although its response was lost. Asking again tells, once.
            if (!op.asked_again and worker.retryAction(action)) {
                op.asked_again = true;
                return true;
            }
            self.remove(index);
            return false;
        }
        op.state = .failed;
        op.failure = outcome.failed.kind;
        op.action = action;
        return true;
    }
    op.state = .sent;
    op.sent_at_ms = Echoes.nowMs(io);
    if (outcome == .sent) {
        if (op.event_id) |old| gpa.free(old);
        op.event_id = gpa.dupe(u8, outcome.sent.event_id) catch null;
    }
    if (op.undo) self.flip(io, worker, index);
    return false;
}

/// Asks for the opposite of a reaction change that the server has. It needs no open room.
fn flip(self: *MessageActions, io: std.Io, worker: *Inbox.Worker, index: usize) void {
    const op = &self.ops.items[index];
    const transaction_id = matrix.send.newTransactionId(io);
    const request: ?Inbox.Action.Request = if (op.kind == .unreact)
        .{ .send_relation = .{ .room_id = op.room, .kind = .{ .reaction = .{ .event_id = op.target, .key = op.key, .shortcode = customName(self.env, op.key) } }, .body = "", .transaction_id = transaction_id } }
    else if (op.event_id) |event_id|
        .{ .redact_event = .{ .room_id = op.room, .event_id = event_id, .transaction_id = transaction_id } }
    else
        null;
    const id = if (request) |r| worker.submit(r) else null;
    op.id = id orelse {
        self.remove(index);
        self.notice = i18n.mark("Could not queue the request.");
        return;
    };
    op.kind = if (op.kind == .unreact) .reaction else .unreact;
    op.transaction_id = transaction_id;
    op.state = .sending;
    op.undo = false;
    op.asked_again = false;
    op.flipped = true;
}

fn remove(self: *MessageActions, index: usize) void {
    var op = self.ops.orderedRemove(index);
    op.deinit();
}

pub fn endForward(self: *MessageActions) void {
    const f = self.forward orelse return;
    std.crypto.secureZero(u8, f.body);
    gpa.free(f.body);
    self.forward = null;
}

fn startForward(self: *MessageActions, m: Inbox.Message) void {
    self.endForward();
    self.forward = .{ .body = gpa.dupe(u8, m.body) catch return, .encrypted = m.encrypted };
}

/// Only texts: other messages would need their file sent again. The copy would show what a spoiler hides.
fn forwardable(m: Inbox.Message) bool {
    return actionable(m) and m.segments.len == 0 and m.media == null and isText(m) and (!m.encrypted or m.decrypted);
}

fn closeMenu(self: *MessageActions) void {
    if (self.menu) |id| gpa.free(id);
    self.menu = null;
    if (self.menu_link) |link| gpa.free(link);
    self.menu_link = null;
    self.menu_page = .actions;
    self.picker_for = null;
}

/// Whether the menu or the picker is over the window.
pub fn isFloating(self: *const MessageActions) bool {
    return self.menu != null or self.picker_for != null;
}

fn find(messages: []const Inbox.Message, event_id: Text) ?Inbox.Message {
    for (messages) |m| {
        if (m.event_id) |id| if (std.mem.eql(u8, id, event_id)) return m;
    }
    return null;
}

fn reacted(m: Inbox.Message, key: Text) bool {
    for (m.reactions) |r| {
        if (std.mem.eql(u8, r.key, key)) return r.reacted_by_me;
    }
    return false;
}

fn actionable(m: Inbox.Message) bool {
    return m.delivery == .synced and m.event_id != null and !m.redacted and m.pin == null and m.call == null;
}

fn editable(env: Env, m: Inbox.Message) bool {
    // The composer has no way to write a part of a text as hidden, so an edit would show it.
    if (!env.can_send or !actionable(m) or m.segments.len > 0 or !std.mem.eql(u8, m.sender, env.me)) return false;
    return isText(m);
}

fn isText(m: Inbox.Message) bool {
    const msgtype = m.msgtype orelse return false;
    return for ([_]Text{ "m.text", "m.emote", "m.notice" }) |text| {
        if (std.mem.eql(u8, msgtype, text)) break true;
    } else false;
}

/// Starts an edit of the last own text message of the pane that is being drawn.
pub fn editLast(self: *MessageActions) void {
    const env = self.env.?;
    var index = env.shown.len;
    while (index > 0) {
        index -= 1;
        const m = env.shown[index];
        if (!editable(env, m)) continue;
        if (env.panel_root) |root| {
            if (!std.mem.eql(u8, m.thread_root_id orelse m.event_id.?, root)) continue;
        } else if (m.thread_root_id) |root| {
            // Shown in its thread only.
            if (find(env.messages, root) != null) continue;
        }
        return self.startEdit(m);
    }
}

fn startEdit(self: *MessageActions, m: Inbox.Message) void {
    const env = self.env.?;
    self.cancel();
    const a = self.arena.allocator();
    const edit = Inbox.Action.clone(a, Relations.Kind.Edit{
        .event_id = m.event_id.?,
        .msgtype = m.msgtype.?,
        .mentions = m.mentions,
        .mentions_room = m.mentions_room,
    }) catch return;
    const original = a.dupe(u8, m.body) catch return;
    self.mode = .{ .edit = .{ .edit = edit, .original = original } };
    self.edit_buffer.set(m.body);
    self.enter(env);
}

fn startReply(self: *MessageActions, m: Inbox.Message) void {
    const env = self.env.?;
    self.cancel();
    const a = self.arena.allocator();
    const root = m.thread_root_id orelse env.panel_root;
    const to = Inbox.Action.clone(a, Relations.Target{ .event_id = m.event_id.?, .sender = m.sender }) catch return;
    const preview = a.dupe(u8, m.preview(a)) catch return;
    const thread: ?Text = if (root) |id| a.dupe(u8, id) catch return else null;
    self.mode = .{ .reply = .{ .to = to, .preview = preview, .root = thread } };
    self.enter(env);
}

fn enter(self: *MessageActions, env: Env) void {
    self.panel_root = if (env.panel_root) |root| self.arena.allocator().dupe(u8, root) catch return self.cancel() else null;
    self.focus_composer = true;
    self.notice = null;
}

/// Whether the composer of the pane that is being drawn has a mode.
pub fn active(self: *const MessageActions) bool {
    const env = self.env.?;
    if (self.mode == .none) return false;
    if (self.panel_root) |root| return std.mem.eql(u8, root, env.panel_root orelse return false);
    return env.panel_root == null;
}

/// The text the composer edits: the edit of an edit, else the draft of the room or thread.
pub fn buffer(self: *MessageActions, draft: *ui.TextBuffer) *ui.TextBuffer {
    return if (self.active() and self.mode == .edit) &self.edit_buffer else draft;
}

/// Sends the composer text as its mode, or the thread panel, says. Clears it and leaves the mode
/// once the request is queued, which then owns the text. An edit that leaves nothing asks whether to
/// delete the message.
pub fn submit(self: *MessageActions, c: *ui.Context, draft: *ui.TextBuffer) void {
    const env = self.env.?;
    const text = self.buffer(draft).text();
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        if (!self.active() or self.mode != .edit) return;
        // The edit goes on if the message is kept.
        if (find(env.messages, self.mode.edit.edit.event_id)) |m| self.openMenu(c, m, .delete, c.rects.get(c.focus));
        return;
    }
    const mode: Mode = if (self.active()) self.mode else .none;
    const queued = switch (mode) {
        .reply => |reply| reply: {
            const root = reply.root orelse break :reply self.send(.reply, reply.to.event_id, "", .{ .reply = reply.to }, text);
            break :reply self.send(.reply, reply.to.event_id, "", .{ .thread = .{ .root = root, .latest = latest(env.messages, root), .reply_to = reply.to } }, text);
        },
        .edit => |edit| std.mem.eql(u8, text, edit.original) or
            self.send(.edit, edit.edit.event_id, "", .{ .edit = edit.edit }, text),
        .thread => |root| self.answer(root, text),
        .none => if (env.panel_root) |root| self.answer(root, text) else false,
    };
    if (!queued) return;
    if (mode != .edit) draft.set("");
    if (mode != .none) self.cancel();
}

/// Sends a text into a thread. False if it could not be queued.
pub fn answer(self: *MessageActions, root: Text, text: Text) bool {
    return self.send(.thread, root, "", .{ .thread = .{ .root = root, .latest = latest(self.env.?.messages, root) } }, text);
}

fn latest(messages: []const Inbox.Message, root: Text) Text {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        const m = messages[index];
        if (m.thread_root_id) |id| if (std.mem.eql(u8, id, root)) if (m.event_id) |event_id| return event_id;
    }
    return root;
}

/// Queues a request and shows its result. False if it could not be queued.
fn send(self: *MessageActions, kind: Op.Kind, target: Text, key: Text, relation: ?Relations.Kind, body: Text) bool {
    const env = self.env.?;
    var index: usize = 0;
    while (index < self.ops.items.len) {
        const op = self.ops.items[index];
        const same_kind = op.kind == kind or (op.isReaction() and (kind == .reaction or kind == .unreact));
        const replaced = op.state == .failed and same_kind and !op.isMessage() and std.mem.eql(u8, op.room, env.room) and
            std.mem.eql(u8, op.target, target) and std.mem.eql(u8, op.key, key);
        if (!replaced) {
            index += 1;
            continue;
        }
        // The same request again keeps its transaction ID, so the server cannot get it twice.
        if (op.kind == kind and std.mem.eql(u8, op.body, body)) {
            self.retry(index);
            return true;
        }
        self.remove(index);
    }
    self.notice = null;
    self.queue(kind, target, key, relation, body) catch {
        self.notice = i18n.mark("Could not queue the request.");
        return false;
    };
    return true;
}

fn queue(self: *MessageActions, kind: Op.Kind, target: Text, key: Text, relation: ?Relations.Kind, body: Text) !void {
    const env = self.env.?;
    var op: Op = .{
        .id = 0,
        .kind = kind,
        .room = &.{},
        .target = &.{},
        .key = &.{},
        .body = &.{},
        .transaction_id = matrix.send.newTransactionId(env.io),
        .at_ms = Echoes.nowMs(env.io),
    };
    errdefer op.deinit();
    op.room = try gpa.dupe(u8, env.room);
    op.target = try gpa.dupe(u8, target);
    op.key = try gpa.dupe(u8, key);
    op.body = try gpa.dupe(u8, body);
    if (relation) |value| if (value == .thread) {
        op.root = try gpa.dupe(u8, value.thread.root);
    };
    try self.ops.ensureUnusedCapacity(gpa, 1);
    var arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa);
    defer arena.deinit();
    // An edit calls only roles that the text did not have.
    const before: Text = if (kind == .edit and self.mode == .edit) self.mode.edit.original else "";
    const called = if (kind == .reply or kind == .thread or kind == .edit) try Mentions.called(arena.allocator(), env.people, body, before) else Mentions.Called{};
    const request: Inbox.Action.Request = if (relation) |value|
        .{ .send_relation = .{ .room_id = env.room, .kind = value, .body = body, .html = htmlOf(env, arena.allocator(), body, relation), .mentions = called.user_ids, .transaction_id = op.transaction_id } }
    else
        .{ .redact_event = .{
            .room_id = env.room,
            .event_id = if (kind == .unreact) ownReaction(env, target, key) orelse return error.Unknown else target,
            .transaction_id = op.transaction_id,
        } };
    op.id = env.worker.submit(request) orelse return error.Refused;
    self.ops.appendAssumeCapacity(op);
}

/// The formulas and custom emojis in what the user typed.
fn htmlOf(env: Env, a: std.mem.Allocator, body: Text, relation: ?Relations.Kind) ?Text {
    const flat = switch (relation orelse return null) {
        .reply, .thread => false,
        .edit => |edit| flat: {
            // The name of a thread stays one.
            if (find(env.messages, edit.event_id)) |m| if (m.starts_thread) return Inbox.Message.threadHtml(a, body) catch null;
            break :flat std.mem.eql(u8, edit.msgtype, "m.emote");
        },
        else => return null,
    };
    return Markdown.author(a, body, Inbox.Emotes.emojis(a, &env.packs) catch &.{}, flat) catch null;
}

fn ownReaction(env: Env, target: Text, key: Text) ?Text {
    const m = find(env.messages, target) orelse return null;
    for (m.reactions) |r| {
        if (std.mem.eql(u8, r.key, key)) return r.own_event_id;
    }
    return null;
}

fn retry(self: *MessageActions, index: usize) void {
    const op = &self.ops.items[index];
    if (!self.env.?.worker.retryAction(op.action.?)) {
        self.notice = i18n.mark("Could not queue the request.");
        return;
    }
    op.action = null;
    op.state = .sending;
}

/// Adds the own reaction, or removes it if it is there.
fn toggle(self: *MessageActions, m: Inbox.Message, key: Text) void {
    const target = m.event_id.?;
    for (self.ops.items, 0..) |*op, index| {
        if (op.state == .failed or !op.isReaction()) continue;
        if (!std.mem.eql(u8, op.target, target) or !std.mem.eql(u8, op.key, key)) continue;
        // The event of a reaction on its way is unknown, so it is taken back once it is there.
        if (op.state == .sending) op.undo = !op.undo else self.flip(self.env.?.io, self.env.?.worker, index);
        return;
    }
    if (reacted(m, key)) {
        _ = self.send(.unreact, target, key, null, "");
    } else if (self.env.?.can_send) {
        _ = self.send(.reaction, target, key, .{ .reaction = .{ .event_id = target, .key = key, .shortcode = customName(self.env, key) } }, "");
        self.noteUse(key);
    }
}

/// Offers the emoji before others from now on, on all devices.
fn noteUse(self: *MessageActions, text: Text) void {
    const key = Emoji.all()[Emoji.find(text) orelse return].text;
    self.picker.use(key);
    _ = self.env.?.worker.submit(.{ .use_emoji = key });
}

fn small(c: *ui.Context, sys: design.System, label: Text) bool {
    return ui.button(c, label, .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked;
}

fn menuShows(self: *const MessageActions, event_id: Text) bool {
    const id = self.menu orelse return false;
    return self.menu_in_panel == (self.env.?.panel_root != null) and std.mem.eql(u8, id, event_id);
}

/// The button that opens the menu of a message, for the keyboard: it only appears with the focus.
/// The pointer has the buttons of `hover`.
pub fn trigger(self: *MessageActions, c: *ui.Context, sys: design.System, m: Inbox.Message) void {
    if (self.env == null or !actionable(m)) return;
    const row = c.stack.getLast();
    ui.key(c, c.print("more:{s}", .{m.event_id.?}));
    const line = ui.div(c).absolute().offset(0, 0).wFull().row().justifyEnd();
    defer line.end();
    const box = ui.div(c).rounded(sys.radius_sm).control();
    defer box.end();
    const interaction = c.interact(box.index, .{ .focusable = true });
    c.addA11y(box.index, .button, sys.t("Message actions"), "", false, true);
    if (c.focus == box.id()) {
        _ = box.px(6).bg(c.theme.surface);
        ui.text(c, "···", .{ .size = 10, .color = c.theme.muted });
    } else _ = box.size(1, 1);
    if (interaction.clicked) self.openActions(c, m, interaction.rect, row);
}

/// `row` is the box of the message.
fn openActions(self: *MessageActions, c: *ui.Context, m: Inbox.Message, at: ?ui.Rect, row: u32) void {
    const link = linkIn(c, row);
    self.openMenu(c, m, .actions, at);
    self.menu_link = gpa.dupe(u8, link orelse return) catch null;
}

/// The address at the pointer or with the keyboard, or else the first one.
fn linkIn(c: *ui.Context, row: u32) ?Text {
    const here = if (c.focus_indicated) c.focus else c.hot;
    var first: ?Text = null;
    for (c.nodes.items[row..]) |node| if (node.content == .text) for (node.content.text.links) |link| {
        const url = for (node.content.text.spans) |span| {
            if (span.start == link.start) break span.link orelse continue;
        } else continue;
        // Spoilers and custom emojis are links too.
        if (std.mem.find(u8, url, ":") == null or std.mem.findAny(u8, url, " \n") != null or std.mem.startsWith(u8, url, "mxc:")) continue;
        if (c.node(link.node).id == here) return url;
        if (first == null) first = url;
    };
    return first;
}

fn openMenu(self: *MessageActions, c: *ui.Context, m: Inbox.Message, page: MenuPage, at: ?ui.Rect) void {
    self.closeMenu();
    self.menu = gpa.dupe(u8, m.event_id.?) catch return;
    self.menu_in_panel = self.env.?.panel_root != null;
    self.menu_page = page;
    self.float(c, at);
    if (page == .react) self.picker.open(c);
}

fn float(self: *MessageActions, c: *ui.Context, at: ?ui.Rect) void {
    self.menu_at = at orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y, .w = 0, .h = 0 };
    self.menu_focus = c.focus;
    // Its keys are not for the composer.
    c.focus = 0;
    c.changed = true;
}

/// The button of a composer that inserts an emoji. `env.panel_root` tells which composer.
pub fn emojiButton(self: *MessageActions, c: *ui.Context, sys: design.System) void {
    ui.key(c, "insert-emoji");
    const at = toolIn(c, sys, .smile, sys.t("Insert emoji"), true) orelse return;
    self.closeMenu();
    self.picker_for = if (self.env.?.panel_root == null) .room else .thread;
    self.float(c, at);
    self.picker.open(c);
}

/// Highlights the row under the pointer and floats its actions over the top right corner. A
/// right-click opens the menu. The keyboard has the button of `trigger`. Call last in `row`.
/// `top` is where the scroll box starts, below which the actions stay.
pub fn hover(self: *MessageActions, c: *ui.Context, sys: design.System, row: ui.Div, m: Inbox.Message, top: ?f32) void {
    // Without the button of `trigger`, a screen reader would take the whole row for one.
    const env = self.env orelse return;
    if (!actionable(m)) return;
    // A message is no button, so it keeps the arrow.
    const hand = c.hand_cursor;
    c.hand_cursor = false;
    const it = row.interaction();
    c.hand_cursor = hand;
    const tk = sys.tokens;
    // The menu shows which message it is for.
    const chosen = m.event_id != null and self.menuShows(m.event_id.?);
    if (it.hovered or chosen) _ = row.bg(if (mentionsUser(env, m)) tk.mention.alpha(0.18) else tk.surface_low);
    if (ContextMenu.asked(c, row)) |at| self.openActions(c, m, at, row.index);
    if (!it.hovered) return;
    if (!sys.chat.hover_actions) return;

    // The pointer on the actions keeps its message hovered, also once that is scrolled away.
    if (it.rect) |r| if (top) |t| if (r.y + r.h <= t) return;
    const lift = if (it.rect) |r| @min(20, r.y - (top orelse r.y)) else 0;
    ui.key(c, "hover-actions");
    const line = ui.div(c).absolute().offset(0, -lift).layer(1).row().wFull().justifyEnd();
    defer line.end();
    const box = ui.div(c).row().p(1).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1).shadowMd();
    defer box.end();
    // Between the buttons, a click is not one on the message behind.
    c.hand_cursor = false;
    _ = box.interaction();
    c.hand_cursor = hand;
    if (env.can_send) {
        if (tool(c, sys, .smile, sys.t("Add reaction"))) |at| self.openMenu(c, m, .react, at);
        if (tool(c, sys, .reply, sys.t("Reply to message")) != null) {
            self.startReply(m);
        }
        if (canStartThread(env, m) and tool(c, sys, threadIcon(m), threadLabel(sys, m)) != null) {
            self.startThread(m.thread_root_id orelse m.event_id.?);
        }
    }
    if (editable(env, m) and tool(c, sys, .edit, sys.t("Edit message")) != null) {
        self.startEdit(m);
    }
    if (forwardable(m) and tool(c, sys, .forward, sys.t("Forward message")) != null) {
        self.startForward(m);
    }
    if (tool(c, sys, .more, sys.t("More actions"))) |at| self.openActions(c, m, at, row.index);
}

fn tool(c: *ui.Context, sys: design.System, kind: design.Icon, label: Text) ?ui.Rect {
    return toolIn(c, sys, kind, label, false);
}

fn toolIn(c: *ui.Context, sys: design.System, kind: design.Icon, label: Text, in_composer: bool) ?ui.Rect {
    ui.key(c, label);
    const box = ui.div(c).size(32, 32).rounded(sys.radius).bg(sys.tokens.surface).center().hover(sys.tokens.surface_highest).control().tooltip(label, .{});
    ui.access.describe(c, box.index, .{ .role = .button, .label = label });
    design.icon(c, kind, 18, if (in_composer) sys.tokens.on_surface_variant else sys.theme.text);
    box.end();
    // Those over a message come with the pointer, and the keyboard has the menu instead.
    const it = c.interact(box.index, .{ .focusable = in_composer });
    return if (it.clicked) it.rect else null;
}

/// Whether somebody else means the user, or everyone here.
pub fn mentionsUser(env: Env, m: Inbox.Message) bool {
    if (m.redacted or std.mem.eql(u8, m.sender, env.me)) return false;
    return m.mentions_room or for (m.mentions) |user| {
        if (std.mem.eql(u8, user, env.me)) break true;
    } else false;
}

fn canStartThread(env: Env, m: Inbox.Message) bool {
    return env.panel_root == null and (m.thread_root_id != null or !m.has_rel_type);
}

fn hasThread(m: Inbox.Message) bool {
    return m.thread_root_id != null or m.thread_reply_count > 0 or m.starts_thread and !m.redacted;
}

fn threadLabel(sys: design.System, m: Inbox.Message) Text {
    return if (hasThread(m)) sys.t("Open thread") else sys.t("Create thread");
}

fn threadIcon(m: Inbox.Message) design.Icon {
    return if (hasThread(m)) .threads else .message_plus;
}

const Choice = enum { react, open_link, copy_address, open_picture, save_media, edit, reply, forward, thread, copy_text, pin, copy_link, report, delete, view_source, copy_id };
const Entry = struct { choice: Choice, label: Text, icon: design.Icon };

const menu_w = 236;
const entry_h = 34;

/// The menu of a message or the emoji picker, over everything. Call last in the window.
pub fn floating(self: *MessageActions, c: *ui.Context, sys: design.System) void {
    if (!self.isFloating()) return;
    if (self.env == null) return self.closeMenu();
    const env = &self.env.?;
    if (self.picker_for) |pane| {
        // A thread panel can close by itself.
        if (pane == .thread and env.open_root == null) return self.closeMenu();
        env.seen_edit_ids.put(gpa, self.picker.query.last_id, {}) catch {};
        // A file cannot answer a message or change one, and the panel of a thread sends none either.
        const offer: EmojiPicker.Offer = .{ .packs = &env.packs, .stickers = pane == .room and self.mode == .none };
        switch (self.picker.view(c, sys, self.menu_at, offer)) {
            .none => {},
            .close => self.closeMenu(),
            .add => self.askPacks(),
            .chosen => |text| {
                self.noteUse(text);
                self.setInsert(pane, text);
                self.closeMenu();
            },
            .custom => |image| {
                self.setInsert(pane, c.print(":{s}: ", .{Inbox.Emotes.typedName(c.alloc(), &env.packs, image) catch image.shortcode}));
                self.closeMenu();
            },
            .sticker => |image| {
                if (self.sticker) |*old| old.deinit();
                self.sticker = null;
                var kept: std.heap.ArenaAllocator = .init(gpa);
                if (Inbox.Action.clone(kept.allocator(), .{ image, env.room })) |copy| {
                    self.sticker = .{ .arena = kept, .image = copy[0], .room = copy[1] };
                } else |_| kept.deinit();
                self.closeMenu();
            },
        }
        return;
    }
    const m = find(env.shown, self.menu.?) orelse return self.closeMenu();
    if (!actionable(m)) return self.closeMenu();
    if (self.menu_in_panel) env.panel_root = env.open_root orelse return self.closeMenu();
    defer env.panel_root = null;
    const done = switch (self.menu_page) {
        .actions => self.actionsPage(c, sys, m),
        .react => react: {
            env.seen_edit_ids.put(gpa, self.picker.query.last_id, {}) catch {};
            switch (self.picker.view(c, sys, self.menu_at, .{ .packs = &env.packs })) {
                .none => break :react false,
                .close, .sticker => {},
                .add => self.wants_packs = self.picker.tab,
                .chosen => |key| self.react(m, key),
                .custom => |image| self.react(m, image.url),
            }
            break :react true;
        },
        .delete => self.deletePage(c, sys, m),
    };
    if (done) {
        self.closeMenu();
        c.changed = true;
    }
}

fn askPacks(self: *MessageActions) void {
    self.wants_packs = self.picker.tab;
    self.closeMenu();
}

pub fn setInsert(self: *MessageActions, pane: Pane, text: Text) void {
    if (self.insert) |old| gpa.free(old.text);
    self.insert = null;
    self.insert = .{ .pane = pane, .text = gpa.dupe(u8, text) catch return };
}

/// Choosing a reaction that is already there keeps it.
fn react(self: *MessageActions, m: Inbox.Message, key: Text) void {
    if (!reacted(m, key)) self.toggle(m, key);
}

/// Whether the message is among the pinned ones of the room.
pub fn pinned(self: *const MessageActions, m: Inbox.Message) bool {
    return isPinned(self.env orelse return false, m.event_id orelse return false);
}

fn isPinned(env: Env, event_id: Text) bool {
    return for (env.pinned) |id| {
        if (std.mem.eql(u8, id, event_id)) break true;
    } else false;
}

fn actionsPage(self: *MessageActions, c: *ui.Context, sys: design.System, m: Inbox.Message) bool {
    const env = self.env.?;
    const tk = sys.tokens;
    const eid = m.event_id.?;
    // Each group has a line over it.
    var groups: [5][5]Entry = undefined;
    var lens: [5]usize = @splat(0);
    const Groups = struct {
        fn add(g: *[5][5]Entry, l: *[5]usize, group: usize, choice: Choice, label: Text, icon: design.Icon) void {
            g[group][l[group]] = .{ .choice = choice, .label = label, .icon = icon };
            l[group] += 1;
        }
    };
    if (self.menu_link != null) {
        Groups.add(&groups, &lens, 4, .open_link, sys.t("Open link"), .go_to);
        Groups.add(&groups, &lens, 4, .copy_address, sys.t("Copy link address"), .link);
    }
    if (m.media) |media| if (!m.redacted) {
        if (ImageCache.isSupportedImageContent(media)) Groups.add(&groups, &lens, 4, .open_picture, sys.t("Open picture"), .expand);
        Groups.add(&groups, &lens, 4, .save_media, sys.t("Save as…"), .arrow_down);
    };
    if (editable(env, m)) Groups.add(&groups, &lens, 0, .edit, sys.t("Edit"), .edit);
    if (env.can_send) Groups.add(&groups, &lens, 0, .reply, sys.t("Reply"), .reply);
    if (forwardable(m)) Groups.add(&groups, &lens, 0, .forward, sys.t("Forward"), .forward);
    if (env.can_send and canStartThread(env, m)) Groups.add(&groups, &lens, 0, .thread, threadLabel(sys, m), threadIcon(m));
    if (isText(m) and (!m.encrypted or m.decrypted)) Groups.add(&groups, &lens, 1, .copy_text, sys.t("Copy text"), .copy);
    // The state event of the room names the message by its ID, also in an encrypted room.
    if (env.can_pin) Groups.add(&groups, &lens, 1, .pin, if (isPinned(env, eid)) sys.t("Unpin") else sys.t("Pin"), .pin);
    Groups.add(&groups, &lens, 1, .copy_link, sys.t("Copy message link"), .link);
    if (!std.mem.eql(u8, m.sender, env.me)) Groups.add(&groups, &lens, 2, .report, sys.t("Report…"), .warning);
    if (env.can_redact_others or std.mem.eql(u8, m.sender, env.me)) Groups.add(&groups, &lens, 2, .delete, sys.t("Delete"), .trash);
    if (m.position != null) Groups.add(&groups, &lens, 3, .view_source, sys.t("View source"), .code);
    Groups.add(&groups, &lens, 3, .copy_id, sys.t("Copy message ID"), .id);

    var h: f32 = 12;
    for (lens) |len| if (len > 0) {
        h += @as(f32, @floatFromInt(len)) * entry_h + 9;
    };
    h += if (env.can_send) 44 + entry_h else -9;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    const pop = design.popover(c, sys, "message-menu", self.menu_at, menu_w, h);
    defer pop.end();
    _ = pop.panel.p(6);
    // A list keeps what is in it for screen readers, which a popover does not.
    ui.access.describe(c, pop.panel.index, .{ .role = .list, .label = sys.t("Message actions") });

    var ids: [24]u64 = undefined;
    var count: usize = 0;
    var chosen: ?Choice = null;
    if (env.can_send) {
        const row = ui.div(c).row().wFull().h(44).itemsCenter().justifyBetween();
        var quick: [6]u16 = undefined;
        for (self.picker.frequent(&quick)) |id| {
            const key = Emoji.all()[id].text;
            ui.key(c, key);
            const box = ui.div(c).size(34, 34).center().rounded(sys.radius).bg(if (reacted(m, key)) tk.surface_highest else tk.surface).hover(tk.surface_highest).control();
            ui.access.describe(c, box.index, .{ .role = .button, .label = Emoji.all()[id].name, .selected = reacted(m, key) });
            ui.text(c, key, .{ .size = 18 });
            box.end();
            if (c.interact(box.index, .{ .focusable = true }).clicked) {
                self.react(m, key);
                row.end();
                return true;
            }
        }
        row.end();
        const it = entryRow(c, sys, .{ .choice = .react, .label = sys.t("Add reaction"), .icon = .smile }, false, true);
        ids[count] = it.id;
        count += 1;
        if (it.clicked) chosen = .react;
    }
    // What is about the thing in the message comes first.
    for ([_]usize{ 4, 0, 1, 2, 3 }) |g| {
        if (lens[g] == 0) continue;
        if (count > 0) {
            const line = ui.div(c).wFull().px(4).py(4);
            design.hLine(c, tk.outline_variant);
            line.end();
        }
        for (groups[g][0..lens[g]]) |entry| {
            const it = entryRow(c, sys, entry, entry.choice == .delete, false);
            ids[count] = it.id;
            count += 1;
            if (it.clicked) chosen = entry.choice;
        }
    }
    if (design.takeListKey(c, false)) |key| {
        const at = std.mem.findScalar(u64, ids[0..count], c.focus);
        c.focus = ids[if (at) |i| (i + if (key == .up) count - 1 else 1) % count else if (key == .up) count - 1 else 0];
    }
    switch (chosen orelse return pop.beside) {
        .react => {
            self.menu_page = .react;
            self.picker.open(c);
            return false;
        },
        .delete => {
            self.menu_page = .delete;
            c.focus = 0;
            c.changed = true;
            return false;
        },
        .edit => self.startEdit(m),
        .reply => self.startReply(m),
        .forward => self.startForward(m),
        .thread => self.startThread(m.thread_root_id orelse eid),
        .open_link => MessageText.follow(c, sys, self.menu_link.?),
        .copy_address => c.clipboard.write(c.clipboard.ctx, self.menu_link.?),
        .open_picture => self.ask(.open_picture, m),
        .save_media => self.ask(.save_media, m),
        .copy_text => c.clipboard.write(c.clipboard.ctx, m.preview(c.alloc())),
        .report => self.ask(.report, m),
        .view_source => self.ask(.source, m),
        .pin => _ = env.worker.submit(.{ .pin_message = .{ .room_id = env.room, .event_id = eid, .pinned = !isPinned(env, eid) } }),
        .copy_link => c.clipboard.write(c.clipboard.ctx, permalink(c, env, eid)),
        .copy_id => c.clipboard.write(c.clipboard.ctx, eid),
    }
    return true;
}

fn entryRow(c: *ui.Context, sys: design.System, entry: Entry, danger: bool, more: bool) ui.Interaction {
    const tk = sys.tokens;
    ui.key(c, @tagName(entry.choice));
    const color = if (danger) tk.@"error" else sys.theme.text;
    const row = ui.div(c).row().wFull().h(entry_h).px(8).gap(10).itemsCenter().rounded(sys.radius_sm).bg(tk.surface_low).hover(if (danger) tk.error_container else tk.surface_highest).control();
    defer row.end();
    ui.access.describe(c, row.index, .{ .role = .button, .label = entry.label });
    ui.text(c, entry.label, .{ .size = sys.size(.body), .weight = .medium, .color = color });
    ui.spacer(c);
    design.icon(c, if (more) .chevron_right else entry.icon, 16, if (danger) color else tk.on_surface_variant);
    return c.interact(row.index, .{ .focusable = true });
}

fn deletePage(self: *MessageActions, c: *ui.Context, sys: design.System, m: Inbox.Message) bool {
    const mine = std.mem.eql(u8, m.sender, self.env.?.me);
    c.focusable_ids.clearRetainingCapacity();
    const pop = design.popover(c, sys, "message-delete", self.menu_at, 280, if (mine) 92 else 124);
    defer pop.end();
    _ = pop.panel.p(12).gap(12);
    // Display names can be faked, so another sender is named by ID.
    ui.text(c, if (mine) sys.t("Delete this message?") else sys.fmt(c, "Delete the message of {s}?", .{design.clip(m.sender)}), .{ .size = sys.size(.body), .weight = .medium, .wrap = true });
    const row = ui.div(c).row().wFull().justifyEnd().gap(8);
    defer row.end();
    const keep = ui.button(c, sys.t("Keep"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked;
    const delete = ui.button(c, sys.t("Delete message"), .{ .variant = .danger, .size = sys.size(.label), .focusable = true }).clicked;
    if (delete and self.send(.redact, m.event_id.?, "", null, "") and self.mode == .edit and std.mem.eql(u8, self.mode.edit.edit.event_id, m.event_id.?)) self.cancel();
    return keep or delete or pop.beside;
}

/// A matrix.to link. Without a server that knows the room, others could not follow it.
/// The address of a room for another user. It is found through the server of `me`.
pub fn roomLink(c: *ui.Context, room: Text, me: Text) Text {
    var out: std.Io.Writer.Allocating = .init(c.alloc());
    writeRoomLink(&out.writer, room, me) catch return room;
    return out.written();
}

fn writeRoomLink(w: *std.Io.Writer, room: Text, me: Text) !void {
    try w.writeAll("https://matrix.to/#/");
    try std.Uri.Component.percentEncode(w, room, isUnreserved);
    if (serverOf(me)) |server| {
        try w.writeAll("?via=");
        try std.Uri.Component.percentEncode(w, server, isUnreserved);
    }
}

fn permalink(c: *ui.Context, env: Env, event_id: Text) Text {
    var out: std.Io.Writer.Allocating = .init(c.alloc());
    writeLink(&out.writer, env, event_id) catch return event_id;
    return out.written();
}

fn writeLink(w: *std.Io.Writer, env: Env, event_id: Text) !void {
    try w.writeAll("https://matrix.to/#/");
    try std.Uri.Component.percentEncode(w, env.room, isUnreserved);
    try w.writeByte('/');
    try std.Uri.Component.percentEncode(w, event_id, isUnreserved);
    var servers: [3]Text = undefined;
    var count: usize = 0;
    servers[0] = serverOf(env.me) orelse return;
    count = 1;
    for (env.members) |member| {
        if (count == servers.len) break;
        const server = serverOf(member.user_id) orelse continue;
        for (servers[0..count]) |known| {
            if (std.mem.eql(u8, known, server)) break;
        } else {
            servers[count] = server;
            count += 1;
        }
    }
    for (servers[0..count], 0..) |server, i| {
        try w.writeAll(if (i == 0) "?via=" else "&via=");
        try std.Uri.Component.percentEncode(w, server, isUnreserved);
    }
}

fn serverOf(user_id: Text) ?Text {
    const at = std.mem.findScalar(u8, user_id, ':') orelse return null;
    return user_id[at + 1 ..];
}

fn isUnreserved(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-._~", ch) != null;
}

/// Shows the card of a user, or their menu at `menu`.
pub fn showUser(self: *MessageActions, user_id: Text, menu: ?ui.Rect) void {
    self.open_user_at = menu;
    if (self.open_user) |old| gpa.free(old);
    self.open_user = gpa.dupe(u8, user_id) catch null;
}

fn startThread(self: *MessageActions, root: Text) void {
    const env = self.env.?;
    if (env.compact) {
        self.cancel();
        self.mode = .{ .thread = self.arena.allocator().dupe(u8, root) catch return };
        self.enter(env);
    } else {
        if (self.open_thread) |old| gpa.free(old);
        self.open_thread = gpa.dupe(u8, root) catch null;
    }
}

/// Reaction counts. Pressing one adds or removes the own reaction.
pub fn pills(self: *MessageActions, c: *ui.Context, sys: design.System, m: Inbox.Message) void {
    if (m.reactions.len == 0) return;
    ui.key(c, "reactions");
    const row = ui.div(c).row().wFull().gap(4).wrapRows(4);
    defer row.end();
    for (m.reactions) |r| {
        const enabled = if (self.env) |env| actionable(m) and (env.can_send or r.reacted_by_me) else false;
        ui.key(c, r.key);
        const is_custom = std.mem.startsWith(u8, r.key, "mxc://");
        const name = if (is_custom) customName(self.env, r.key) orelse sys.t("Unknown emoji") else design.clip(r.key);
        if (design.reactionPill(c, sys, c.print("{s} {d}", .{ name, r.count }), if (is_custom) r.key else null, c.print("{d}", .{r.count}), r.reacted_by_me, enabled)) self.toggle(m, r.key);
    }
}

/// The shortcode of a custom emoji in one of the known packs.
fn customName(from: ?Env, url: Text) ?Text {
    const env = from orelse return null;
    for (env.packs) |packs| for (packs) |pack| for (pack.images) |image| {
        if (std.mem.eql(u8, image.url, url)) return image.shortcode;
    };
    return null;
}

/// What the composer is doing, with a way out.
pub fn banner(self: *MessageActions, c: *ui.Context, sys: design.System) void {
    if (!self.active()) return;
    const tk = sys.tokens;
    ui.key(c, "composer-mode");
    const row = ui.div(c).row().wFull().px(8).py(4).itemsCenter().gap(8).rounded(sys.radius_sm).bg(tk.surface).border(tk.outline_variant).borderW(1);
    defer row.end();
    const label = switch (self.mode) {
        .none => unreachable,
        .reply => |reply| sys.fmt(c, "Replying to {s}", .{design.personName(c, self.env.?.members, reply.to.sender)}),
        .edit => sys.t("Editing message"),
        .thread => sys.t("Replying in thread"),
    };
    ui.text(c, label, .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
    // The quoted text gets only the space that is left, on one line.
    const quote = ui.div(c).row().w(0).grow().clip();
    if (self.mode == .reply) MessageText.plainText(c, sys, std.mem.sliceTo(self.mode.reply.preview, '\n'), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
    quote.end();
    if (small(c, sys, sys.t("Cancel"))) {
        self.cancel();
        c.changed = true;
    }
}

/// The room timeline leaves out a thread message whose root it has.
fn hiddenInThread(env: Env, op: Op) bool {
    const root = op.root orelse return false;
    if (find(env.messages, root) == null) return false;
    return !std.mem.eql(u8, root, env.open_root orelse return true);
}

/// Failed requests of the room, each with Retry under its original transaction ID.
pub fn failures(self: *MessageActions, c: *ui.Context, sys: design.System) void {
    const env = self.env orelse return;
    if (self.notice) |text| ui.text(c, sys.tr(text), .{ .size = sys.size(.caption), .color = sys.tokens.warning, .wrap = true });
    var index: usize = 0;
    while (index < self.ops.items.len) {
        const op = self.ops.items[index];
        if (op.state != .failed or !std.mem.eql(u8, op.room, env.room) or (op.isMessage() and !hiddenInThread(env, op))) {
            index += 1;
            continue;
        }
        ui.key(c, c.print("failed:{d}", .{op.id}));
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        ui.text(c, sys.fmt(c, "Could not {s}: {s}", .{ sys.tr(op.label()), sys.tr(op.failure.text()) }), .{ .size = sys.size(.caption), .color = sys.tokens.warning, .wrap = true });
        if (small(c, sys, sys.t("Retry"))) {
            self.retry(index);
            c.changed = true;
        } else if (small(c, sys, sys.t("Dismiss"))) {
            self.remove(index);
            c.changed = true;
            continue;
        }
        index += 1;
    }
}

/// Says under the message `m` that it was not sent. A failed reply or thread message has its reason,
/// Retry and Dismiss. Of another one, which the caller dismisses, true once the user wants that.
pub fn failedMessage(self: *MessageActions, c: *ui.Context, sys: design.System, m: Inbox.Message, can_dismiss: bool) bool {
    ui.key(c, "failed-message");
    const row = ui.div(c).row().wFull().itemsCenter().gap(6).wrapRows(2);
    defer row.end();
    design.icon(c, .warning, 13, sys.tokens.@"error");
    ui.text(c, sys.t("Failed to send"), .{ .size = sys.size(.label), .weight = .semibold, .color = sys.tokens.@"error" });
    const id = m.transaction_id orelse return false;
    for (self.ops.items, 0..) |op, index| {
        if (!op.isMessage() or op.state != .failed or !std.mem.eql(u8, &op.transaction_id, id)) continue;
        ui.text(c, sys.fmt(c, "Could not {s}: {s}", .{ sys.tr(op.label()), sys.tr(op.failure.text()) }), .{ .size = sys.size(.caption), .color = c.theme.muted });
        if (small(c, sys, sys.t("Retry"))) {
            self.retry(index);
            c.changed = true;
        } else if (small(c, sys, sys.t("Dismiss"))) {
            self.remove(index);
            c.changed = true;
        }
        return false;
    }
    return can_dismiss and small(c, sys, sys.t("Dismiss"));
}

/// The part of composing that the room composer and the thread composer share, run after the
/// field: focus on a new mode and ArrowUp in an empty field.
pub fn afterField(self: *MessageActions, c: *ui.Context, field: ui.TextFieldResult, text: *ui.TextBuffer) void {
    const env = self.env.?;
    if (text.last_id != 0) env.seen_edit_ids.put(gpa, text.last_id, {}) catch {};
    if (!field.focused or self.mode != .none or text.text().len != 0) return;
    var up = c.input.key == .up;
    for (c.input.opsFor(text.last_id)) |op| {
        if (op == .command and op.command == .move_up) up = true;
    }
    if (up) {
        self.editLast();
        c.changed = true;
    }
}

/// Says whom the text of a composer mentions.
pub fn roleNote(self: *const MessageActions, c: *ui.Context, sys: design.System, text: *const ui.TextBuffer) void {
    Mentions.note(c, sys, text.text(), if (text == &self.edit_buffer) self.mode.edit.original else "");
}

/// Writes the chosen emoji at the caret, and focuses the field of a mode that was just entered.
/// Call before drawing the field.
pub fn takeFocus(self: *MessageActions, c: *ui.Context, text: *ui.TextBuffer) void {
    const pane: Pane = if (self.env.?.panel_root == null) .room else .thread;
    if (self.insert) |insert| if (insert.pane == pane) {
        defer gpa.free(insert.text);
        self.insert = null;
        const len = text.text().len;
        var from = len;
        var to = len;
        if (text.want_caret) |caret| {
            from = @min(caret, len);
            to = from;
        } else if (c.edits.get(text.last_id)) |edit| {
            from = @min(edit.caret, edit.anchor, len);
            to = @min(@max(edit.caret, edit.anchor), len);
        }
        if (text.replace(from, to, insert.text) == insert.text.len) text.want_caret = from + insert.text.len;
        text.focus();
        c.changed = true;
    };
    if (!self.focus_composer or !self.active()) return;
    self.focus_composer = false;
    text.focus();
}

/// The composer of the thread panel. `env.panel_root` names the thread.
pub fn threadComposer(self: *MessageActions, c: *ui.Context, sys: design.System, draft: *ui.TextBuffer, draft_key: Text) void {
    const env = self.env.?;
    const tk = sys.tokens;
    const wrap = ui.div(c).column().wFull().p(10).gap(6).bg(tk.surface);
    defer wrap.end();
    if (!env.can_send) {
        ui.text(c, sys.t("Thread replies need encryption in this room."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        return;
    }
    self.banner(c, sys);
    const box = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    const text = self.buffer(draft);
    self.takeFocus(c, text);
    self.mentions.view(c, sys, text);
    self.roleNote(c, sys, text);
    if (sys.spelling) |spelling| spelling.view(c, sys, text);
    const editing = text == &self.edit_buffer;
    ui.key(c, c.print("thread-composer:{d}:{s}:{s}", .{ env.generation, draft_key, if (editing) self.mode.edit.edit.event_id else "" }));
    const field = design.composer(c, sys, text, sys.t("Reply in thread…"), sys.size(.label));
    self.afterField(c, field, text);
    design.hLine(c, tk.outline_variant);
    const foot = ui.div(c).row().wFull().itemsCenter().gap(8);
    ui.text(c, if (editing) sys.t("Editing reply") else sys.t("In thread"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    ui.spacer(c);
    self.emojiButton(c, sys);
    const clicked = ui.button(c, if (editing) sys.t("Save") else sys.t("Reply"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked;
    foot.end();
    if (field.submitted or clicked) {
        self.submit(c, draft);
        c.changed = true;
    }
}
