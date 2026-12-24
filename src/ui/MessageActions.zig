//! Reply, edit, react, delete and thread actions on messages, and the composer mode they set.
//! A request shows as done at once (`project`), until a sync delivers the result or it fails.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const matrix = @import("matrix");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Mentions = @import("Mentions.zig");
const Inbox = @import("../Inbox.zig");
const Echoes = @import("Echoes.zig");
const session_mod = @import("../session.zig");
const Relations = Inbox.Action.Relations;
const MessageActions = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const reaction_keys = [_]Text{ "👍", "👎", "❤️", "😄", "🎉", "👀" };
const reaction_names = [_]Text{ "Like", "Dislike", "Love", "Laugh", "Party", "Eyes" };

/// How a reaction is shown. NanoUI draws no colour emoji on Linux, so the fixed set has names
/// there, while the server still gets the emoji.
pub fn reactionLabel(key: Text) Text {
    if (builtin.os.tag == .linux) for (reaction_keys, reaction_names) |known, name| {
        if (std.mem.eql(u8, key, known)) return name;
    };
    return key;
}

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
    avatars: ?*@import("Avatars.zig") = null,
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
    /// The text of a reply, an edit or a thread message.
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

    const Kind = enum { reply, edit, thread, reaction, unreact, redact };

    /// It adds a row to the timeline, which shows its failure.
    fn isMessage(self: Op) bool {
        return self.kind == .reply or self.kind == .thread;
    }

    fn isReaction(self: Op) bool {
        return self.kind == .reaction or self.kind == .unreact;
    }

    fn label(self: Op) Text {
        return switch (self.kind) {
            .reply => "send reply",
            .edit => "save edit",
            .thread => "send to thread",
            .reaction => "add reaction",
            .unreact => "remove reaction",
            .redact => "delete message",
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
/// Message whose actions are shown.
mentions: Mentions = .{},
menu: ?[]u8 = null,
menu_in_panel: bool = false,
menu_page: MenuPage = .actions,
ops: std.ArrayList(Op) = .empty,
/// Text of a message to forward, for the owner to ask for the room.
forward: ?Forward = null,
/// Set for the owner to show this thread.
open_thread: ?[]u8 = null,
/// Set for the owner to show the card of this user.
open_user: ?[]u8 = null,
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
    self.arena.deinit();
    self.edit_buffer.deinit();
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
    self.notice = null;
}

/// Closes the innermost layer. False if there was none.
pub fn escape(self: *MessageActions) bool {
    if (self.mentions.escape()) return true;
    if (self.menu != null) self.closeMenu() else if (self.mode != .none) self.cancel() else return false;
    return true;
}

/// Follows the synced messages of `env.room`.
pub fn update(self: *MessageActions) void {
    const env = self.env.?;
    const target: ?Text = switch (self.mode) {
        .none => null,
        .reply => |reply| reply.to.event_id,
        .edit => |edit| edit.edit.event_id,
        .thread => |root| root,
    };
    if (target) |id| if (find(env.messages, id)) |m| if (m.redacted) {
        self.cancel();
        self.notice = "The message was deleted.";
    };
    const now = Echoes.nowMs(env.io);
    // The sync shows only the last of several edits.
    for (self.ops.items, 0..) |op, index| {
        if (op.kind != .edit or op.state == .sending or !std.mem.eql(u8, op.room, env.room) or !visible(env.messages, op)) continue;
        for (self.ops.items[0..index]) |*older| {
            if (older.kind == .edit and std.mem.eql(u8, older.target, op.target) and std.mem.eql(u8, older.room, op.room)) older.sent_at_ms = 0;
        }
    }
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
        if (shown or arrived or stale) self.remove(index) else index += 1;
    }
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
            },
            .redact => m.* = .{
                .sender = m.sender,
                .body = "Message deleted",
                .time = m.time,
                .timestamp_ms = m.timestamp_ms,
                .position = m.position,
                .event_id = m.event_id,
                .transaction_id = m.transaction_id,
                .redacted = true,
                .thread_root_id = m.thread_root_id,
                .thread_reply_count = m.thread_reply_count,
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
    try list.append(a, .{
        .sender = env.me,
        .body = try a.dupe(u8, op.body),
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
            .body = if (quoted) |m| m.body else null,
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
        .{ .send_relation = .{ .room_id = op.room, .kind = .{ .reaction = .{ .event_id = op.target, .key = op.key } }, .body = "", .transaction_id = transaction_id } }
    else if (op.event_id) |event_id|
        .{ .redact_event = .{ .room_id = op.room, .event_id = event_id, .transaction_id = transaction_id } }
    else
        null;
    const id = if (request) |r| worker.submit(r) else null;
    op.id = id orelse {
        self.remove(index);
        self.notice = "Could not queue the request.";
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

/// Only texts: other messages would need their file sent again.
fn forwardable(m: Inbox.Message) bool {
    return actionable(m) and m.media == null and isText(m) and (!m.encrypted or m.decrypted);
}

fn closeMenu(self: *MessageActions) void {
    if (self.menu) |id| gpa.free(id);
    self.menu = null;
    self.menu_page = .actions;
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
    return m.delivery == .synced and m.event_id != null and !m.redacted;
}

fn editable(env: Env, m: Inbox.Message) bool {
    if (!env.can_send or !actionable(m) or !std.mem.eql(u8, m.sender, env.me)) return false;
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
    const preview = a.dupe(u8, m.body) catch return;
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
/// once the request is queued, which then owns the text.
pub fn submit(self: *MessageActions, draft: *ui.TextBuffer) void {
    const env = self.env.?;
    const text = self.buffer(draft).text();
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
    const mode: Mode = if (self.active()) self.mode else .none;
    const queued = switch (mode) {
        .reply => |reply| reply: {
            const root = reply.root orelse break :reply self.send(.reply, reply.to.event_id, "", .{ .reply = reply.to }, text);
            break :reply self.send(.reply, reply.to.event_id, "", .{ .thread = .{ .root = root, .latest = latest(env.messages, root), .reply_to = reply.to } }, text);
        },
        .edit => |edit| std.mem.eql(u8, text, edit.original) or
            self.send(.edit, edit.edit.event_id, "", .{ .edit = edit.edit }, text),
        .thread => |root| self.send(.thread, root, "", .{ .thread = .{ .root = root, .latest = latest(env.messages, root) } }, text),
        .none => if (env.panel_root) |root|
            self.send(.thread, root, "", .{ .thread = .{ .root = root, .latest = latest(env.messages, root) } }, text)
        else
            false,
    };
    if (!queued) return;
    if (mode != .edit) draft.set("");
    if (mode != .none) self.cancel();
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
        self.notice = "Could not queue the request.";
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
    const request: Inbox.Action.Request = if (relation) |value|
        .{ .send_relation = .{ .room_id = env.room, .kind = value, .body = body, .transaction_id = op.transaction_id } }
    else
        .{ .redact_event = .{
            .room_id = env.room,
            .event_id = if (kind == .unreact) ownReaction(env, target, key) orelse return error.Unknown else target,
            .transaction_id = op.transaction_id,
        } };
    op.id = env.worker.submit(request) orelse return error.Refused;
    self.ops.appendAssumeCapacity(op);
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
        self.notice = "Could not queue the request.";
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
        _ = self.send(.reaction, target, key, .{ .reaction = .{ .event_id = target, .key = key } }, "");
    }
}

fn small(c: *ui.Context, label: Text) bool {
    return ui.button(c, label, .{ .variant = .ghost, .size = 11, .focusable = true }).clicked;
}

fn menuShows(self: *const MessageActions, event_id: Text) bool {
    const id = self.menu orelse return false;
    return self.menu_in_panel == (self.env.?.panel_root != null) and std.mem.eql(u8, id, event_id);
}

/// The button that shows the actions of a message, for the keyboard: it only appears with the focus.
/// The pointer has the buttons of `hover`.
pub fn trigger(self: *MessageActions, c: *ui.Context, m: Inbox.Message) void {
    if (self.env == null or !actionable(m)) return;
    ui.key(c, c.print("more:{s}", .{m.event_id.?}));
    const line = ui.div(c).absolute().offset(0, 0).wFull().row().justifyEnd();
    defer line.end();
    const box = ui.div(c).rounded(design.radii.sm).control();
    defer box.end();
    const interaction = c.interact(box.index, .{ .focusable = true });
    c.addA11y(box.index, .button, "Message actions", "", false, true);
    if (c.focus == box.id()) {
        _ = box.px(6).bg(c.theme.surface);
        ui.text(c, "···", .{ .size = 10, .color = c.theme.muted });
    } else _ = box.size(1, 1);
    if (interaction.clicked) self.toggleMenu(c, m, .actions);
}

fn toggleMenu(self: *MessageActions, c: *ui.Context, m: Inbox.Message, page: MenuPage) void {
    const open = self.menuShows(m.event_id.?) and self.menu_page == page;
    self.closeMenu();
    if (!open) {
        self.menu = gpa.dupe(u8, m.event_id.?) catch null;
        self.menu_in_panel = self.env.?.panel_root != null;
        self.menu_page = page;
    }
    c.changed = true;
}

/// Highlights the row under the pointer and floats its actions over the top right corner. A
/// right-click opens the menu. The keyboard has the button of `trigger`. Call last in `row`.
/// `top` is where the scroll box starts, below which the actions stay.
pub fn hover(self: *MessageActions, c: *ui.Context, sys: design.System, row: ui.Div, m: Inbox.Message, top: ?f32) void {
    // A message is no button, so it keeps the arrow.
    const hand = c.hand_cursor;
    c.hand_cursor = false;
    const it = row.interaction();
    c.hand_cursor = hand;
    if (!it.hovered) return;
    const tk = sys.tokens;
    _ = row.bg(tk.surface_low);
    const env = self.env orelse return;
    if (!actionable(m)) return;
    if (it.secondary_clicked) self.toggleMenu(c, m, .actions);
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
        if (tool(c, sys, .smile, "Add reaction")) self.toggleMenu(c, m, .react);
        if (tool(c, sys, .reply, "Reply to message")) {
            self.closeMenu();
            self.startReply(m);
        }
        if (canStartThread(env, m) and tool(c, sys, .forum, "Open thread")) {
            self.closeMenu();
            self.startThread(m.thread_root_id orelse m.event_id.?);
        }
    }
    if (editable(env, m) and tool(c, sys, .edit, "Edit message")) {
        self.closeMenu();
        self.startEdit(m);
    }
    if (forwardable(m) and tool(c, sys, .forward, "Forward message")) {
        self.closeMenu();
        self.startForward(m);
    }
    if (tool(c, sys, .more, "More actions")) self.toggleMenu(c, m, .actions);
}

fn tool(c: *ui.Context, sys: design.System, kind: design.Icon, label: Text) bool {
    ui.key(c, label);
    const box = ui.div(c).size(32, 32).rounded(sys.radius).bg(sys.tokens.surface).center().hover(sys.tokens.surface_highest).control().tooltip(label, .{});
    ui.access.describe(c, box.index, .{ .role = .button, .label = label });
    design.icon(c, kind, 18, sys.theme.text);
    box.end();
    return box.clicked();
}

fn canStartThread(env: Env, m: Inbox.Message) bool {
    return env.panel_root == null and (m.thread_root_id != null or !m.has_rel_type);
}

/// The actions of the message whose button was pressed.
pub fn bar(self: *MessageActions, c: *ui.Context, m: Inbox.Message) void {
    const env = self.env orelse return;
    if (!actionable(m) or !self.menuShows(m.event_id.?)) return;
    const eid = m.event_id.?;
    ui.key(c, "message-actions");
    const row = ui.div(c).row().wFull().itemsCenter().gap(4).wrapRows(4);
    defer row.end();
    var done = false;
    switch (self.menu_page) {
        .actions => {
            if (env.can_send) {
                if (small(c, "Reply")) {
                    self.startReply(m);
                    done = true;
                }
                if (small(c, "React")) self.menu_page = .react;
                if (canStartThread(env, m) and small(c, "Reply in thread")) {
                    self.startThread(m.thread_root_id orelse eid);
                    done = true;
                }
            }
            if (editable(env, m) and small(c, "Edit")) {
                self.startEdit(m);
                done = true;
            }
            if (forwardable(m) and small(c, "Forward")) {
                self.startForward(m);
                done = true;
            }
            // The state event of the room names the message by its ID, also in an encrypted room.
            if (env.can_pin) {
                const pinned = for (env.pinned) |id| {
                    if (std.mem.eql(u8, id, eid)) break true;
                } else false;
                if (small(c, if (pinned) "Unpin" else "Pin")) {
                    _ = env.worker.submit(.{ .pin_message = .{ .room_id = env.room, .event_id = eid, .pinned = !pinned } });
                    done = true;
                }
            }
            if ((env.can_redact_others or std.mem.eql(u8, m.sender, env.me)) and small(c, "Delete")) self.menu_page = .delete;
        },
        .react => for (reaction_keys) |key| {
            ui.key(c, key);
            if (ui.button(c, reactionLabel(key), .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) {
                // Choosing a reaction that is already there keeps it.
                if (!reacted(m, key)) self.toggle(m, key);
                done = true;
            }
        },
        .delete => {
            // Display names can be faked, so another sender is named by ID.
            if (std.mem.eql(u8, m.sender, env.me))
                ui.text(c, "Delete this message?", .{ .size = 11 })
            else
                ui.text(c, c.print("Delete the message of {s}?", .{design.clip(m.sender)}), .{ .size = 11, .wrap = true });
            if (ui.button(c, "Delete message", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
                _ = self.send(.redact, eid, "", null, "");
                done = true;
            }
            if (small(c, "Keep")) done = true;
        },
    }
    if (done) {
        self.closeMenu();
        c.changed = true;
    }
}

pub fn showUser(self: *MessageActions, user_id: Text) void {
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
        const env = self.env orelse {
            design.badge(c, c.print("{s} {d}", .{ reactionLabel(r.key), r.count }), sys.tokens.surface_low, sys.theme.text, sys.tokens.outline_variant);
            continue;
        };
        const disabled = !actionable(m) or (!env.can_send and !r.reacted_by_me);
        ui.key(c, r.key);
        if (ui.button(c, c.print("{s} {d}", .{ reactionLabel(r.key), r.count }), .{ .variant = if (r.reacted_by_me) .primary else .secondary, .size = 11, .focusable = true, .disabled = disabled }).clicked) {
            self.toggle(m, r.key);
            c.changed = true;
        }
    }
}

/// What the composer is doing, with a way out.
pub fn banner(self: *MessageActions, c: *ui.Context, sys: design.System) void {
    if (!self.active()) return;
    const tk = sys.tokens;
    ui.key(c, "composer-mode");
    const row = ui.div(c).row().wFull().px(8).py(4).itemsCenter().gap(8).rounded(design.radii.sm).bg(tk.surface).border(tk.outline_variant).borderW(1);
    defer row.end();
    const label = switch (self.mode) {
        .none => unreachable,
        .reply => |reply| c.print("Replying to {s}", .{reply.to.sender}),
        .edit => "Editing message",
        .thread => "Replying in thread",
    };
    ui.text(c, label, .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
    // The quoted text gets only the space that is left, on one line.
    const quote = ui.div(c).row().w(0).grow().clip();
    if (self.mode == .reply) ui.text(c, std.mem.sliceTo(self.mode.reply.preview, '\n'), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
    quote.end();
    if (small(c, "Cancel")) {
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
    if (self.notice) |text| ui.text(c, text, .{ .size = 11, .color = sys.tokens.warning, .wrap = true });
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
        ui.text(c, c.print("Could not {s}: {t}", .{ op.label(), op.failure }), .{ .size = 11, .color = sys.tokens.warning, .wrap = true });
        if (small(c, "Retry")) {
            self.retry(index);
            c.changed = true;
        } else if (small(c, "Dismiss")) {
            self.remove(index);
            c.changed = true;
            continue;
        }
        index += 1;
    }
}

/// Retry and Dismiss of a failed reply or thread message. False if `m` is not one.
pub fn failedMessage(self: *MessageActions, c: *ui.Context, m: Inbox.Message) bool {
    const id = m.transaction_id orelse return false;
    for (self.ops.items, 0..) |op, index| {
        if (!op.isMessage() or op.state != .failed or !std.mem.eql(u8, &op.transaction_id, id)) continue;
        ui.text(c, c.print("Could not {s}: {t}", .{ op.label(), op.failure }), .{ .size = 11, .color = c.theme.muted });
        if (small(c, "Retry")) {
            self.retry(index);
            c.changed = true;
        } else if (small(c, "Dismiss")) {
            self.remove(index);
            c.changed = true;
        }
        return true;
    }
    return false;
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

/// Focuses the field of a mode that was just entered. Call before drawing it.
pub fn takeFocus(self: *MessageActions, text: *ui.TextBuffer) void {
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
        ui.text(c, "Thread replies need encryption in this room.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
        return;
    }
    self.banner(c, sys);
    const box = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    const text = self.buffer(draft);
    self.takeFocus(text);
    self.mentions.view(c, sys, env.members, env.me, text);
    const editing = text == &self.edit_buffer;
    ui.key(c, c.print("thread-composer:{d}:{s}:{s}", .{ env.generation, draft_key, if (editing) self.mode.edit.edit.event_id else "" }));
    const field = design.composer(c, sys, text, "Reply in thread...", sys.scaleFont(12));
    self.afterField(c, field, text);
    design.hLine(c, tk.outline_variant);
    const foot = ui.div(c).row().wFull().itemsCenter().justifyBetween();
    ui.text(c, if (editing) "Editing reply" else "In thread", .{ .size = 11, .color = tk.on_surface_variant });
    const clicked = ui.button(c, if (editing) "Save" else "Reply", .{ .variant = .primary, .size = 12, .focusable = true }).clicked;
    foot.end();
    if (field.submitted or clicked) {
        self.submit(draft);
        c.changed = true;
    }
}
