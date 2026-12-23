//! Reply, edit, react, delete and thread actions on messages, and the composer mode they set.
//! Nothing is echoed locally: the next sync delivers the result.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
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
    worker: *Inbox.Worker,
    room: Text,
    me: Text,
    /// False where nothing can be sent. A redaction carries no content, so it stays possible.
    can_send: bool,
    /// Whether the room may let the account delete messages of others.
    can_redact_others: bool = false,
    messages: []const Inbox.Message,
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
    /// Whose text this is. Null for reactions and redactions.
    draft_key: ?[]u8,
    state: enum { sending, sent, failed } = .sending,
    failure: Inbox.Action.Failure.Kind = .internal,
    action: ?Inbox.Action = null,

    const Kind = enum { reply, edit, thread, reaction, unreact, redact };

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
        if (self.draft_key) |key| gpa.free(key);
        if (self.action) |*action| action.deinit();
    }
};

env: ?Env = null,
/// Owns the strings of `mode` and `panel_root`.
arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
mode: Mode = .none,
/// Thread panel whose composer has the mode. Null for the room composer.
panel_root: ?Text = null,
edit_buffer: ui.TextBuffer = .{},
/// Message whose actions are shown.
menu: ?[]u8 = null,
menu_in_panel: bool = false,
menu_page: enum { actions, react, delete } = .actions,
ops: std.ArrayList(Op) = .empty,
/// Set for the owner to show this thread.
open_thread: ?[]u8 = null,
focus_composer: bool = false,
notice: ?Text = null,

pub fn deinit(self: *MessageActions) void {
    self.cancel();
    self.closeMenu();
    for (self.ops.items) |*op| op.deinit();
    self.ops.deinit(gpa);
    if (self.open_thread) |root| gpa.free(root);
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
    var index: usize = 0;
    while (index < self.ops.items.len) {
        if (self.ops.items[index].state == .sent) self.remove(index) else index += 1;
    }
}

/// Closes the innermost layer. False if there was none.
pub fn escape(self: *MessageActions) bool {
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
    var index: usize = 0;
    while (index < self.ops.items.len) {
        const op = self.ops.items[index];
        const visible = op.state == .sent and std.mem.eql(u8, op.room, env.room) and if (find(env.messages, op.target)) |m| switch (op.kind) {
            .reaction => reacted(m, op.key),
            .unreact => !reacted(m, op.key),
            .redact => m.redacted,
            else => true,
        } else false;
        if (visible) self.remove(index) else index += 1;
    }
}

pub const Cleared = struct {
    /// The draft that was sent, if its text is still `text`.
    draft_key: ?Text = null,
    text: Text = "",
    /// The action is kept for Retry and must not be freed.
    kept: bool = false,
};

/// Takes a completed relation or redaction. The result borrows from `action` and from this value.
pub fn complete(self: *MessageActions, action: Inbox.Action) Cleared {
    const index = for (self.ops.items, 0..) |op, index| {
        if (op.id == action.id) break index;
    } else return .{};
    const op = &self.ops.items[index];
    const outcome = action.outcome.?;
    if (outcome == .failed) {
        op.state = .failed;
        op.failure = outcome.failed.kind;
        op.action = action;
        return .{ .kept = true };
    }
    const body = if (action.request == .send_relation) action.request.send_relation.body else "";
    var cleared: Cleared = .{};
    switch (op.kind) {
        .reply, .thread => {
            cleared = .{ .draft_key = op.draft_key, .text = body };
            if (self.modeIs(op.kind, op.target)) self.cancel();
        },
        // Text typed while the edit was on its way keeps the mode.
        .edit => if (self.modeIs(.edit, op.target) and std.mem.eql(u8, self.edit_buffer.text(), body)) self.cancel(),
        .reaction, .unreact, .redact => {
            op.state = .sent;
            return .{};
        },
    }
    // The draft key outlives the removed operation until the caller is done with it.
    if (cleared.draft_key != null) {
        cleared.draft_key = self.arena.allocator().dupe(u8, cleared.draft_key.?) catch null;
    }
    self.remove(index);
    return cleared;
}

fn modeIs(self: *const MessageActions, kind: Op.Kind, target: Text) bool {
    return switch (self.mode) {
        .none => false,
        .reply => |reply| kind == .reply and std.mem.eql(u8, reply.to.event_id, target),
        .edit => |edit| kind == .edit and std.mem.eql(u8, edit.edit.event_id, target),
        .thread => |root| kind == .thread and std.mem.eql(u8, root, target),
    };
}

fn remove(self: *MessageActions, index: usize) void {
    var op = self.ops.orderedRemove(index);
    op.deinit();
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
    const msgtype = m.msgtype orelse return false;
    return for ([_]Text{ "m.text", "m.emote", "m.notice" }) |text| {
        if (std.mem.eql(u8, msgtype, text)) break true;
    } else false;
}

/// Starts an edit of the last own text message of the pane that is being drawn.
pub fn editLast(self: *MessageActions) void {
    const env = self.env.?;
    var index = env.messages.len;
    while (index > 0) {
        index -= 1;
        const m = env.messages[index];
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

pub fn isSending(self: *const MessageActions, draft_key: Text) bool {
    for (self.ops.items) |op| {
        if (op.state == .sending) if (op.draft_key) |key| if (std.mem.eql(u8, key, draft_key)) return true;
    }
    return false;
}

/// Sends the composer text as its mode, or the thread panel, says. The text stays until success.
pub fn submit(self: *MessageActions, draft_key: Text, text: Text) void {
    const env = self.env.?;
    if (std.mem.trim(u8, text, " \t\r\n").len == 0 or self.isSending(draft_key)) return;
    const mode: Mode = if (self.active()) self.mode else .none;
    switch (mode) {
        .reply => |reply| if (reply.root) |root| {
            self.send(.reply, reply.to.event_id, "", draft_key, .{ .thread = .{ .root = root, .latest = latest(env.messages, root), .reply_to = reply.to } }, text);
        } else self.send(.reply, reply.to.event_id, "", draft_key, .{ .reply = reply.to }, text),
        .edit => |edit| if (std.mem.eql(u8, text, edit.original)) {
            self.cancel();
        } else self.send(.edit, edit.edit.event_id, "", draft_key, .{ .edit = edit.edit }, text),
        .thread => |root| self.send(.thread, root, "", draft_key, .{ .thread = .{ .root = root, .latest = latest(env.messages, root) } }, text),
        .none => if (env.panel_root) |root| {
            self.send(.thread, root, "", draft_key, .{ .thread = .{ .root = root, .latest = latest(env.messages, root) } }, text);
        },
    }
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

/// The same request again keeps its transaction ID, so the server cannot get it twice. A text is
/// matched by its draft and target, anything else by target and key.
fn send(self: *MessageActions, kind: Op.Kind, target: Text, key: Text, draft_key: ?Text, relation: ?Relations.Kind, body: Text) void {
    const env = self.env.?;
    for (self.ops.items, 0..) |op, index| {
        if (!std.mem.eql(u8, op.room, env.room) or !std.mem.eql(u8, op.target, target) or !std.mem.eql(u8, op.key, key)) continue;
        if (draft_key) |wanted| {
            if (op.kind != kind or !std.mem.eql(u8, op.draft_key orelse continue, wanted)) continue;
        } else if (op.draft_key != null) continue;
        // Waiting for the server or for sync.
        if (op.state != .failed) return;
        if (op.kind == kind and (draft_key == null or std.mem.eql(u8, op.action.?.request.send_relation.body, body))) return self.retry(index);
        self.remove(index);
        break;
    }
    self.notice = null;
    const request: Inbox.Action.Request = if (relation) |value|
        .{ .send_relation = .{ .room_id = env.room, .kind = value, .body = body } }
    else
        .{ .redact_event = .{ .room_id = env.room, .event_id = if (kind == .unreact) ownReaction(env, target, key) orelse return else target } };
    self.track(kind, target, key, draft_key, env.worker.submit(request)) catch {
        self.notice = "Could not queue the request.";
    };
}

fn track(self: *MessageActions, kind: Op.Kind, target: Text, key: Text, draft_key: ?Text, id: ?u64) !void {
    var op: Op = .{ .id = id orelse return error.Refused, .kind = kind, .room = &.{}, .target = &.{}, .key = &.{}, .draft_key = null };
    errdefer op.deinit();
    op.room = try gpa.dupe(u8, self.env.?.room);
    op.target = try gpa.dupe(u8, target);
    op.key = try gpa.dupe(u8, key);
    if (draft_key) |value| op.draft_key = try gpa.dupe(u8, value);
    try self.ops.append(gpa, op);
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
    if (reacted(m, key)) return self.send(.unreact, target, key, null, null, "");
    if (!self.env.?.can_send) return;
    self.send(.reaction, target, key, null, .{ .reaction = .{ .event_id = target, .key = key } }, "");
}

fn pending(self: *const MessageActions, event_id: Text, key: Text) bool {
    for (self.ops.items) |op| {
        if (op.state != .failed and op.draft_key == null and std.mem.eql(u8, op.target, event_id) and std.mem.eql(u8, op.key, key)) return true;
    }
    return false;
}

fn small(c: *ui.Context, label: Text) bool {
    return ui.button(c, label, .{ .variant = .ghost, .size = 11, .focusable = true }).clicked;
}

fn menuShows(self: *const MessageActions, event_id: Text) bool {
    const id = self.menu orelse return false;
    return self.menu_in_panel == (self.env.?.panel_root != null) and std.mem.eql(u8, id, event_id);
}

/// The button that shows the actions of a message.
pub fn trigger(self: *MessageActions, c: *ui.Context, m: Inbox.Message) void {
    if (self.env == null or !actionable(m)) return;
    // Not `ui.button`, whose padding would make every row taller.
    ui.key(c, c.print("more:{s}", .{m.event_id.?}));
    const box = ui.div(c).px(6).rounded(design.radii.sm).control();
    const interaction = c.interact(box.index, .{ .focusable = true });
    c.addA11y(box.index, .button, "Message actions", "", false, true);
    ui.text(c, "···", .{ .size = 10, .color = c.theme.muted });
    box.end();
    if (interaction.clicked) {
        const open = self.menuShows(m.event_id.?);
        self.closeMenu();
        if (!open) {
            self.menu = gpa.dupe(u8, m.event_id.?) catch null;
            self.menu_in_panel = self.env.?.panel_root != null;
        }
        c.changed = true;
    }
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
                if (env.panel_root == null and (m.thread_root_id != null or !m.has_rel_type) and small(c, "Reply in thread")) {
                    self.startThread(m.thread_root_id orelse eid);
                    done = true;
                }
            }
            if (editable(env, m) and small(c, "Edit")) {
                self.startEdit(m);
                done = true;
            }
            if ((env.can_redact_others or std.mem.eql(u8, m.sender, env.me)) and small(c, "Delete")) self.menu_page = .delete;
        },
        .react => for (reaction_keys) |key| {
            ui.key(c, key);
            if (ui.button(c, reactionLabel(key), .{ .variant = .ghost, .size = 13, .focusable = true, .disabled = self.pending(eid, key) }).clicked) {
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
                self.send(.redact, eid, "", null, null, "");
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
        const disabled = !actionable(m) or (!env.can_send and !r.reacted_by_me) or self.pending(m.event_id.?, r.key);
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
    if (self.mode == .reply) ui.text(c, self.mode.reply.preview, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
    ui.spacer(c);
    if (small(c, "Cancel")) {
        self.cancel();
        c.changed = true;
    }
}

/// Failed requests of the room, each with Retry under its original transaction ID.
pub fn failures(self: *MessageActions, c: *ui.Context, sys: design.System) void {
    const env = self.env orelse return;
    if (self.notice) |text| ui.text(c, text, .{ .size = 11, .color = sys.tokens.warning, .wrap = true });
    var index: usize = 0;
    while (index < self.ops.items.len) {
        const op = self.ops.items[index];
        if (op.state != .failed or !std.mem.eql(u8, op.room, env.room)) {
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
    const editing = text == &self.edit_buffer;
    ui.key(c, c.print("thread-composer:{d}:{s}:{s}", .{ env.generation, draft_key, if (editing) self.mode.edit.edit.event_id else "" }));
    const field = ui.textField(c, text, .{ .placeholder = "Reply in thread...", .width = .fill, .size = sys.scaleFont(12), .multiline = true });
    self.afterField(c, field, text);
    design.hLine(c, tk.outline_variant);
    const foot = ui.div(c).row().wFull().itemsCenter().justifyBetween();
    ui.text(c, if (editing) "Editing reply" else "In thread", .{ .size = 11, .color = tk.on_surface_variant });
    const clicked = ui.button(c, if (editing) "Save" else "Reply", .{ .variant = .primary, .size = 12, .focusable = true, .disabled = self.isSending(draft_key) }).clicked;
    foot.end();
    if (field.submitted or clicked) {
        self.submit(draft_key, text.text());
        c.changed = true;
    }
}
