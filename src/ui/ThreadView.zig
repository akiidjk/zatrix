const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const MessageActions = @import("MessageActions.zig");
const Avatars = @import("Avatars.zig");
const ContextMenu = @import("ContextMenu.zig");
const MessageText = @import("MessageText.zig");
const Locations = @import("Locations.zig");
const Polls = @import("Polls.zig");
const Playback = @import("Playback.zig");
const LinkPreviews = @import("LinkPreviews.zig");
const Markdown = @import("../client/Markdown.zig");
const MediaContent = @import("matrix").media_events.MediaContent;
const Workspace = @import("../Workspace.zig");
const ReplyLine = @import("ReplyLine.zig");
const session_mod = @import("../session.zig");
const ThreadView = @This();

pub const Reply = struct {
    sender: []const u8,
    /// What to call the sender, if not that.
    label: ?[]const u8 = null,
    initials: []const u8,
    time: []const u8,
    body: []const u8,
    edited: bool = false,
    redacted: bool = false,
    /// For a line like "* Alice waves".
    name: []const u8 = "",
    msgtype: ?[]const u8 = null,
    literal: bool = false,
    rich: []const Markdown.Block = &.{},
    spoilers: MessageText.Spoilers = .{},
    card: ?struct { message: Inbox.Message, actions: ?*MessageActions } = null,
    /// Of a real message, for what is wrong with it.
    message: ?Inbox.Message = null,
};

/// What a signed-in thread panel can do.
pub const Live = struct {
    actions: *MessageActions,
    playback: *Playback,
    previews: *LinkPreviews,
    /// Whether the room is encrypted.
    encrypted: bool = false,
    /// Composer text of the open thread.
    draft: ?*ui.TextBuffer = null,
    draft_key: []const u8 = "",
    /// Whether the room has messages before the loaded ones that can be asked for.
    can_load: bool = false,
};

pub const Action = union(enum) {
    none,
    select_thread: []const u8,
    /// Show the form for a new thread.
    begin,
    /// Start a thread with the name and the first message of the form.
    create,
    /// Load earlier messages of the room, where the rest of the thread is.
    load_earlier,
    /// Go to this message.
    jump: []const u8,
    back_to_list,
    save: MediaContent,
};

draft: ui.TextBuffer = .{},
local_replies: std.ArrayList([]u8) = .empty,
/// The form for a new thread shows in place of the list.
is_creating: bool = false,
/// What the user calls it.
name: ui.TextBuffer = .{},
/// The message with its name, on its way to the server. The first answer waits in the draft for it.
first: ?First = null,
create_failed: bool = false,
/// Up to where the user has seen each thread, by the hash of its root, and each room when it first
/// opened, by that of its ID.
/// ponytail: only for this session. A receipt with a `thread_id` would last, and reach other devices.
seen: std.AutoHashMapUnmanaged(u64, i64) = .empty,
/// That of the open room.
room: u64 = 0,
/// The threads of the open room in this frame.
now: []const Thread = &.{},
/// As of the last frame, for what is drawn before the messages.
has_unread: bool = false,
recent: Recent = .{},
/// The answer in the open thread to go to, by the hash of its ID, and the one that was gone to.
wanted: ?u64 = null,
marked: ?u64 = null,

/// The user can leave the room and come back while it is on its way.
/// ponytail: one at a time. With another one the first message of the earlier one stays a draft.
const First = struct { room: u64, transaction_id: [32]u8, name: u64, after: i64 };

/// The newest threads of the open room for the list of rooms.
pub const Recent = struct {
    pub const max = 5;
    pub const Item = struct { root_id: []const u8, title: []const u8, unread: usize };

    arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
    room_id: []const u8 = "",
    items: []const Item = &.{},

    pub fn of(self: *const Recent, room_id: []const u8) []const Item {
        return if (std.mem.eql(u8, self.room_id, room_id)) self.items else &.{};
    }

    fn clear(self: *Recent) void {
        self.room_id = "";
        self.items = &.{};
        _ = self.arena.reset(.free_all);
    }

    fn isSame(self: *const Recent, room_id: []const u8, items: []const Item) bool {
        if (!std.mem.eql(u8, self.room_id, room_id) or self.items.len != items.len) return false;
        for (self.items, items) |a, b| {
            if (a.unread != b.unread or !std.mem.eql(u8, a.root_id, b.root_id) or !std.mem.eql(u8, a.title, b.title)) return false;
        }
        return true;
    }

    /// True if that is something new.
    fn set(self: *Recent, room_id: []const u8, items: []const Item) error{OutOfMemory}!bool {
        if (self.isSame(room_id, items)) return false;
        self.clear();
        errdefer self.clear();
        const a = self.arena.allocator();
        const kept = try a.alloc(Item, items.len);
        for (kept, items) |*to, item| to.* = .{ .root_id = try a.dupe(u8, item.root_id), .title = try a.dupe(u8, item.title), .unread = item.unread };
        self.room_id = try a.dupe(u8, room_id);
        self.items = kept;
        return true;
    }
};

/// A thread as far as its messages are loaded.
pub const Thread = struct {
    root_id: []const u8,
    root: ?Inbox.Message = null,
    count: usize = 0,
    last: ?Inbox.Message = null,
    unread: usize = 0,
};

/// The threads of the loaded messages, the one with the newest answer first.
pub fn collect(self: *const ThreadView, a: std.mem.Allocator, messages: []const Inbox.Message, me: []const u8) error{OutOfMemory}![]Thread {
    var found: std.StringArrayHashMapUnmanaged(Thread) = .empty;
    for (messages) |m| {
        const root_id = m.thread_root_id orelse continue;
        const thread = (try found.getOrPutValue(a, root_id, .{ .root_id = root_id })).value_ptr;
        thread.count += 1;
        thread.last = m;
        if (std.mem.eql(u8, m.sender, me) or m.redacted) continue;
        const since = self.seen.get(hashOf(me, root_id)) orelse self.seen.get(self.room) orelse continue;
        if ((m.position orelse continue) > since) thread.unread += 1;
    }
    for (messages) |m| {
        const id = m.event_id orelse continue;
        const thread = found.getPtr(id) orelse if (m.thread_reply_count > 0 or m.starts_thread and !m.redacted) (try found.getOrPutValue(a, id, .{ .root_id = id })).value_ptr else continue;
        thread.root = m;
        thread.count = @max(thread.count, m.thread_reply_count);
    }
    std.mem.sortUnstable(Thread, found.values(), {}, isNewer);
    return found.values();
}

pub fn update(self: *ThreadView, c: *ui.Context, sys: design.System, messages: []const Inbox.Message, me: []const u8, room_id: []const u8) void {
    self.now = self.collect(c.alloc(), messages, me) catch &.{};
    const has_unread = for (self.now) |thread| {
        if (thread.unread > 0) break true;
    } else false;
    if (has_unread != self.has_unread) c.changed = true;
    self.has_unread = has_unread;
    var items: [Recent.max]Recent.Item = undefined;
    const count = @min(items.len, self.now.len);
    for (items[0..count], self.now[0..count]) |*item, thread| item.* = .{ .root_id = thread.root_id, .title = title(c, sys, thread), .unread = thread.unread };
    if (self.recent.set(room_id, items[0..count]) catch false) c.changed = true;
}

/// The start of its first message, which is its name if it was given one.
fn title(c: *ui.Context, sys: design.System, thread: Thread) []const u8 {
    const root = thread.root orelse return sys.t("Thread of an older message");
    const text = design.clipTo(std.mem.trim(u8, root.preview(c.alloc()), " \t\r\n"), max_name);
    return if (text.len > 0) text else sys.t("Thread");
}

/// In bytes.
const max_name = 100;

/// What the form says, or else how the first message starts.
pub fn nameFor(self: *const ThreadView, text: []const u8) []const u8 {
    for ([_][]const u8{ self.name.text(), text }) |from| {
        const name = design.clipTo(std.mem.trim(u8, from, " \t\r\n"), max_name);
        if (name.len > 0) return name;
    }
    return "";
}

/// The thread that `m` started, if it did.
pub fn of(self: *const ThreadView, m: Inbox.Message) ?Thread {
    const id = m.event_id orelse return null;
    for (self.now) |thread| if (std.mem.eql(u8, thread.root_id, id)) return thread;
    return if (m.thread_reply_count > 0) .{ .root_id = id, .root = m, .count = m.thread_reply_count } else null;
}

fn isNewer(_: void, a: Thread, b: Thread) bool {
    return if (at(a) == at(b)) std.mem.lessThan(u8, a.root_id, b.root_id) else at(a) > at(b);
}

fn at(thread: Thread) i64 {
    const m = thread.last orelse thread.root orelse return std.math.minInt(i64);
    // One on its way is the newest.
    return m.position orelse std.math.maxInt(i64);
}

/// Each account numbers its messages on its own.
fn hashOf(me: []const u8, id: []const u8) u64 {
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, me), id);
}

/// Notes what the user sees. `open_root` is the thread in front of them, if any. What was there when
/// the room first opened is not new.
pub fn see(self: *ThreadView, allocator: std.mem.Allocator, messages: []const Inbox.Message, me: []const u8, room_id: []const u8, open_root: ?[]const u8) void {
    self.room = hashOf(me, room_id);
    var newest: ?i64 = null;
    for (messages) |m| if (m.position) |position| {
        newest = @max(newest orelse position, position);
    };
    const position = newest orelse return;
    _ = self.seen.getOrPutValue(allocator, self.room, position) catch {};
    if (open_root) |root| self.seen.put(allocator, hashOf(me, root), position) catch {};
}

/// Shows the list, or the form for a new thread.
/// One that is on its way goes on.
pub fn restart(self: *ThreadView, is_creating: bool) void {
    self.is_creating = is_creating;
    self.create_failed = false;
}

pub fn roomChanged(self: *ThreadView) void {
    self.restart(false);
    self.name.set("");
    self.recent.clear();
    self.room = 0;
    self.wanted = null;
    self.marked = null;
    self.has_unread = false;
}

pub const Started = union(enum) {
    waiting,
    /// The message with this transaction ID did not go out.
    failed: [32]u8,
    root: []const u8,
};

/// What became of a new thread. It can begin once the server has its name.
pub fn started(self: *ThreadView, messages: []const Inbox.Message, me: []const u8, room_id: []const u8) Started {
    const sent = self.first orelse return .waiting;
    if (sent.room != hashOf(me, room_id)) return .waiting;
    self.room = sent.room;
    const m = for (messages) |m| {
        if (std.mem.eql(u8, m.transaction_id orelse continue, &sent.transaction_id)) break m;
    } else for (messages) |m| {
        // Not every server tells which transaction it was. An older one can have the same name.
        if (!m.starts_thread or m.transaction_id != null or (m.position orelse continue) <= sent.after) continue;
        if (std.mem.eql(u8, m.sender, me) and hashOf("", m.body) == sent.name) break m;
    } else return .waiting;
    if (m.delivery == .failed) {
        _ = self.refused(sent.transaction_id, m.body);
        return .{ .failed = sent.transaction_id };
    }
    const root = m.event_id orelse return .waiting;
    self.first = null;
    return .{ .root = root };
}

/// Notes the message with the name of a new thread, which was just sent after `messages`.
pub fn expect(self: *ThreadView, messages: []const Inbox.Message, me: []const u8, room_id: []const u8, transaction_id: [32]u8, name: []const u8) void {
    var after: i64 = std.math.minInt(i64);
    for (messages) |m| after = @max(after, m.position orelse continue);
    self.first = .{ .room = hashOf(me, room_id), .transaction_id = transaction_id, .name = hashOf("", name), .after = after };
}

/// Puts a name that did not go out back into the form. False if it is some other message.
pub fn refused(self: *ThreadView, transaction_id: [32]u8, name: []const u8) bool {
    const sent = self.first orelse return false;
    if (!std.mem.eql(u8, &sent.transaction_id, &transaction_id)) return false;
    self.first = null;
    // Another room has its own form.
    if (sent.room == self.room) {
        self.name.set(name);
        self.is_creating = true;
        self.create_failed = true;
    }
    return true;
}

pub const sample_root: Reply = .{
    .sender = "Morgan",
    .initials = "ER",
    .time = "14:08",
    .body = "The new plan is in the design room. Have a look when you can.",
};

pub const sample_replies = [_]Reply{
    .{ .sender = "Sam", .initials = "MV", .time = "14:12", .body = "Does it cover the theme settings too?" },
    .{ .sender = "Morgan", .initials = "ER", .time = "14:14", .body = "Yes, colors and spacing are in." },
    .{ .sender = "Kim", .initials = "ST", .time = "14:17", .body = "I tried it in a small window too. Works." },
};

pub fn deinit(self: *ThreadView, allocator: std.mem.Allocator) void {
    for (self.local_replies.items) |msg| allocator.free(msg);
    self.local_replies.deinit(allocator);
    self.seen.deinit(allocator);
    self.draft.deinit();
    self.name.deinit();
    self.recent.arena.deinit();
}

pub fn reset(self: *ThreadView, allocator: std.mem.Allocator) void {
    for (self.local_replies.items) |msg| allocator.free(msg);
    self.local_replies.clearRetainingCapacity();
    self.draft.set("");
}

/// Renders the contextual Thread View panel.
pub fn view(
    self: *ThreadView,
    c: *ui.Context,
    sys: design.System,
    allocator: std.mem.Allocator,
    room_title: []const u8,
    current_user: []const u8,
    read_only: bool,
    is_preview: bool,
    live_messages: []const Inbox.Message,
    active_root_id: ?[]const u8,
    live: ?Live,
) Action {
    const tk = sys.tokens;

    const wrap = ui.div(c).column().wFull().grow().bg(tk.surface_low);
    defer wrap.end();

    if (!is_preview) {
        return self.viewLive(c, sys, room_title, live_messages, active_root_id, live);
    }

    {
        const hdr = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8).bg(tk.surface_low);
        design.icon(c, .threads, 14, tk.on_surface_variant);
        ui.text(c, sys.fmt(c, "Thread in {s}", .{room_title}), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    {
        const root_box = ui.div(c).column().wFull().p(12).gap(6).bg(tk.surface);
        _ = renderReplyRow(c, sys, sample_root, null);
        root_box.end();
    }
    design.hLine(c, tk.outline_variant);

    {
        ui.key(c, "thread-replies");
        const stream = ui.div(c).column().wFull().grow().scrollY().p(12).gap(12);
        ui.text(c, sys.count(c, sample_replies.len + self.local_replies.items.len, "1 reply", "{d} replies"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
        for (sample_replies) |rep| {
            _ = renderReplyRow(c, sys, rep, null);
        }
        for (self.local_replies.items, 0..) |body, i| {
            ui.key(c, c.print("local-reply:{d}", .{i}));
            _ = renderReplyRow(c, sys, .{
                .sender = current_user,
                .initials = "YO",
                .time = sys.t("Now"),
                .body = body,
            }, null);
        }
        stream.end();
    }

    design.hLine(c, tk.outline_variant);

    // Thread reply composer (preview only)
    {
        const comp = ui.div(c).column().wFull().p(10).gap(6).bg(tk.surface);
        if (read_only) {
            ui.text(c, sys.t("You cannot reply here."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        } else {
            const box = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
            const submitted = design.composer(c, sys, &self.draft, sys.t("Reply in thread…"), sys.size(.label)).submitted;
            const foot = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            ui.text(c, sys.t("In thread (preview)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
            const clicked = ui.button(c, sys.t("Reply"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked;
            foot.end();
            box.end();
            if (submitted or clicked) {
                const txt = std.mem.trim(u8, self.draft.text(), " \t\r\n");
                if (txt.len > 0) {
                    if (allocator.dupe(u8, txt)) |copy| {
                        self.local_replies.append(allocator, copy) catch allocator.free(copy);
                        self.draft.set("");
                        c.changed = true;
                    } else |_| {}
                }
            }
        }
        comp.end();
    }
    return .none;
}

fn viewLive(
    self: *ThreadView,
    c: *ui.Context,
    sys: design.System,
    room_title: []const u8,
    messages: []const Inbox.Message,
    active_root_id: ?[]const u8,
    live: ?Live,
) Action {
    const tk = sys.tokens;
    var action: Action = .none;

    if (active_root_id) |root_id| {
        const actions: ?*MessageActions = if (live) |l| l.actions else null;
        if (actions) |a| a.env.?.panel_root = root_id;
        defer if (actions) |a| {
            a.env.?.panel_root = null;
        };
        const thread: Thread = for (self.now) |known| {
            if (std.mem.eql(u8, known.root_id, root_id)) break known;
        } else .{ .root_id = root_id, .root = for (messages) |m| {
            if (std.mem.eql(u8, m.event_id orelse continue, root_id)) break m;
        } else null };
        {
            const hdr = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8).bg(tk.surface_low);
            defer hdr.end();
            if (ui.button(c, sys.t("All threads"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                action = .back_to_list;
            }
            design.icon(c, .threads, 14, tk.on_surface_variant);
            const name = ui.div(c).row().w(0).grow().minW(0);
            defer name.end();
            ui.text(c, title(c, sys, thread), .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
        }
        design.hLine(c, tk.outline_variant);

        {
            ui.key(c, c.print("live-thread:{s}", .{root_id}));
            const stream = ui.div(c).column().wFull().grow().scrollY().p(12).gap(12);
            defer stream.end();
            // The newest answer is in view, as in a room.
            c.node(stream.index).style.follow_end = true;
            const top: ?f32 = if (c.rects.get(stream.id())) |r| r.y else null;
            var loaded: usize = 0;
            for (messages) |m| loaded += @intFromBool(std.mem.eql(u8, m.thread_root_id orelse continue, root_id));
            if (thread.root) |root| {
                ui.key(c, "thread-root");
                const box = c.nodes.items.len;
                action = renderLiveMessage(c, sys, root, live, top) orelse action;
                self.goTo(c, sys, stream, @intCast(box), root);
            } else ui.text(c, sys.t("The first message of this thread is not loaded."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
            const line = ui.div(c).row().wFull().itemsCenter().gap(8);
            ui.text(c, if (thread.count == 0) sys.t("No replies yet") else sys.count(c, thread.count, "1 reply", "{d} replies"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            const rule = ui.div(c).column().grow();
            design.hLine(c, tk.outline_variant);
            rule.end();
            line.end();
            const is_part = thread.root == null or loaded < thread.count;
            if (is_part and live != null and live.?.can_load and design.link(c, sys, sys.t("Load earlier messages"))) action = .load_earlier;
            for (messages, 0..) |m, idx| {
                if (!std.mem.eql(u8, m.thread_root_id orelse continue, root_id)) continue;
                if (m.transaction_id orelse m.event_id) |id| ui.key(c, c.print("tmsg:{s}", .{id})) else ui.key(c, c.print("tmsg:{d}", .{idx}));
                const box = c.nodes.items.len;
                action = renderLiveMessage(c, sys, m, live, top) orelse action;
                self.goTo(c, sys, stream, @intCast(box), m);
            }
            if (action == .jump) {
                // One that is not loaded yet is gone to once it is.
                self.wanted = hashOf("", action.jump);
                self.marked = self.wanted;
                c.changed = true;
            }
            if (action == .jump) for (messages) |m| {
                const id = m.event_id orelse continue;
                if (!std.mem.eql(u8, id, action.jump)) continue;
                if (!std.mem.eql(u8, id, root_id) and !std.mem.eql(u8, m.thread_root_id orelse "", root_id)) break;
                action = .none;
                break;
            };
        }

        design.hLine(c, tk.outline_variant);
        if (live) |l| if (l.draft) |draft| l.actions.threadComposer(c, sys, draft, l.draft_key);
        return action;
    }

    if (live) |l| if (l.draft) |draft| if (self.is_creating) return self.form(c, sys, l, draft);

    const can_begin = if (live) |l| l.actions.env.?.can_send else false;
    {
        const hdr = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8).bg(tk.surface_low);
        design.icon(c, .threads, 14, tk.on_surface_variant);
        const name = ui.div(c).row().grow().minW(0);
        ui.text(c, sys.fmt(c, "Threads in {s}", .{room_title}), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        name.end();
        if (can_begin and design.iconButton(c, "thread-new", .plus, false, sys, sys.t("Create thread"))) action = .begin;
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    if (self.now.len == 0) {
        const empty = ui.div(c).column().wFull().grow().p(20).itemsCenter().justifyCenter().gap(8);
        design.icon(c, .threads, 22, tk.on_surface_variant);
        ui.text(c, sys.t("No threads yet"), .{ .size = sys.size(.message), .weight = .semibold });
        ui.text(c, sys.t("A thread keeps a side topic together, outside of the main conversation. Start one here, or point at a message and choose “Create thread”."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
        if (can_begin and ui.button(c, sys.t("Create thread"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked) action = .begin;
        ui.text(c, sys.t("Threads of the loaded messages show here."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
        empty.end();
        return action;
    }

    ui.key(c, "live-thread-list");
    const list = ui.div(c).column().wFull().grow().scrollY().p(8).gap(2);
    defer list.end();
    const members: []const Inbox.RoomMember = if (live) |l| l.actions.env.?.members else &.{};
    for (self.now) |thread| {
        ui.key(c, c.print("thread:{s}", .{thread.root_id}));
        const row = ui.div(c).column().wFull().px(10).py(8).gap(3).rounded(sys.radius).hover(tk.surface_high).control();
        const name = title(c, sys, thread);
        {
            const top = ui.div(c).row().wFull().itemsCenter().gap(6);
            defer top.end();
            design.icon(c, .threads, 13, tk.on_surface_variant);
            const box = ui.div(c).row().w(0).grow().minW(0);
            ui.text(c, name, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
            box.end();
            if (thread.unread > 0) design.statusChip(c, sys, sys.fmt(c, "{d} new", .{thread.unread}), .info);
        }
        const count = if (thread.count == 0) sys.t("No replies yet") else sys.count(c, thread.count, "1 reply", "{d} replies");
        ui.text(c, count, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        lastAnswer(c, sys, members, thread);
        row.end();
        ui.access.describe(c, row.index, .{ .role = .button, .label = c.print("{s}, {s}", .{ name, count }) });
        if (c.interact(row.index, .{ .focusable = true }).clicked) action = .{ .select_thread = thread.root_id };
    }
    return action;
}

/// Marks the message that a reply led to, and scrolls to it once. `box` is its node.
fn goTo(self: *ThreadView, c: *ui.Context, sys: design.System, stream: ui.Div, box: u32, m: Inbox.Message) void {
    const id = hashOf("", m.event_id orelse return);
    if (self.marked != id) return;
    _ = (ui.Div{ .c = c, .index = box }).bg(sys.theme.surface_hover);
    if (self.wanted != id) return;
    // A box that is new has a place from the next frame on.
    c.changed = true;
    const view_rect = c.rects.get(stream.id()) orelse return;
    const rect = c.rects.get(c.node(box).id) orelse return;
    self.wanted = null;
    ui.setScrollOffset(c, stream.id(), .y, @max(0, ui.scrollOffset(c, stream.id(), .y) + rect.y - view_rect.y - 40));
}

/// Who answered last, what and when, on one line.
fn lastAnswer(c: *ui.Context, sys: design.System, members: []const Inbox.RoomMember, thread: Thread) void {
    const last = thread.last orelse return;
    const tk = sys.tokens;
    const line = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer line.end();
    const who = ui.div(c).row().maxW(140).itemsCenter().gap(4);
    const author_style = sys.people.styleOf(last.sender);
    const name_color = sys.roleColor(author_style.color);
    if (author_style.icon) |kind| design.icon(c, @import("Moderation.zig").roleIconKind(kind), 11, if (author_style.color != null) name_color else tk.on_surface_variant);
    const name = design.personName(c, members, last.sender);
    Avatars.mark(c, sys, last.sender, name, 16);
    ui.text(c, name, .{ .size = sys.size(.caption), .weight = .semibold, .color = name_color, .truncate = .ellipsis });
    who.end();
    // Takes what is left, however long it is.
    const text = ui.div(c).row().w(0).grow().minW(0).clip();
    MessageText.plainText(c, sys, last.preview(c.alloc()), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
    text.end();
    if (last.delivery == .synced) ui.text(c, sys.chat.clock.time(c, last), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
}

/// The box under a message that has a thread. True when it was pressed.
pub fn summary(c: *ui.Context, sys: design.System, members: []const Inbox.RoomMember, thread: Thread) bool {
    const tk = sys.tokens;
    ui.key(c, "msg-thread");
    const outer = ui.div(c).column().wFull().maxW(440).px(10).py(6).gap(2).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).hover(tk.surface_high).control();
    const count = if (thread.count == 0) sys.t("No replies yet") else sys.count(c, thread.count, "1 reply", "{d} replies");
    {
        const top = ui.div(c).row().itemsCenter().gap(6);
        defer top.end();
        design.icon(c, .threads, 13, sys.theme.accent);
        ui.text(c, count, .{ .size = sys.size(.caption), .weight = .semibold });
        if (thread.unread > 0) design.statusChip(c, sys, sys.fmt(c, "{d} new", .{thread.unread}), .info);
        ui.text(c, sys.t("Open thread"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    }
    lastAnswer(c, sys, members, thread);
    outer.end();
    ui.access.describe(c, outer.index, .{ .role = .button, .label = count });
    return c.interact(outer.index, .{ .focusable = true }).clicked;
}

/// Asks for the name of a new thread and its first message.
fn form(self: *ThreadView, c: *ui.Context, sys: design.System, live: Live, draft: *ui.TextBuffer) Action {
    const tk = sys.tokens;
    var action: Action = .none;
    {
        const hdr = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8).bg(tk.surface_low);
        defer hdr.end();
        if (ui.button(c, sys.t("All threads"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) action = .back_to_list;
        ui.text(c, sys.t("New thread"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
    }
    design.hLine(c, tk.outline_variant);
    const wrap = ui.div(c).column().wFull().p(12).gap(8);
    defer wrap.end();
    ui.text(c, sys.t("The room shows the name of the thread. The messages stay in the thread."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    if (self.create_failed) ui.text(c, sys.t("Could not create the thread. Try again."), .{ .size = sys.size(.label), .color = tk.@"error", .wrap = true });
    if (self.first) |first| if (first.room == self.room) {
        ui.text(c, sys.t("Creating the thread…"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        return action;
    };
    if (sys.field(c, &self.name, sys.t("Thread name"), sys.t("New thread"), false)) draft.focus();
    ui.text(c, sys.t("First message"), .{ .size = sys.size(.label), .weight = .medium });
    const field_box = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    live.actions.mentions.view(c, sys, draft);
    live.actions.roleNote(c, sys, draft);
    if (sys.spelling) |spelling| spelling.view(c, sys, draft);
    ui.key(c, c.print("thread-first:{s}", .{live.draft_key}));
    const field = design.composer(c, sys, draft, sys.t("Write a message"), sys.size(.label));
    for ([_]u64{ draft.last_id, self.name.last_id }) |id| if (id != 0) live.actions.env.?.seen_edit_ids.put(std.heap.c_allocator, id, {}) catch {};
    field_box.end();
    const foot = ui.div(c).row().wFull().justifyEnd();
    const is_empty = std.mem.trim(u8, draft.text(), " \t\r\n").len == 0;
    const clicked = ui.button(c, sys.t("Create thread"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = is_empty }).clicked;
    foot.end();
    if ((field.submitted or clicked) and !is_empty) return .create;
    return action;
}

/// What the user asks for with it, if the owner of the panel has to do that.
fn renderLiveMessage(c: *ui.Context, sys: design.System, m: Inbox.Message, live: ?Live, top: ?f32) ?Action {
    const actions: ?*MessageActions = if (live) |l| l.actions else null;
    var action: ?Action = null;
    const members: []const Inbox.RoomMember = if (actions) |a| if (a.env) |env| env.members else &.{} else &.{};
    const label = design.personName(c, members, m.sender);
    var col = ui.div(c).column().wFull().gap(4);
    if (actions) |a| if (a.env) |env| if (MessageActions.mentionsUser(env, m)) design.mentionMark(c, sys, &col);
    const avatars: ?*Avatars = if (actions) |a| if (a.env) |env| env.avatars else null else null;
    if (m.reply_to) |reply| if (ReplyLine.view(c, sys, members, avatars, reply, 26, 8)) {
        action = .{ .jump = reply.event_id };
    };
    const user_hit = renderReplyRow(c, sys, .{
        .sender = m.sender,
        .label = label,
        .initials = Workspace.initial(label),
        .time = switch (m.delivery) {
            .synced => sys.chat.clock.time(c, m),
            .pending => sys.t("Sending…"),
            .queued_offline => sys.t("Queued offline"),
            .sent => sys.t("Sent"),
            // Under the message, with what can be done.
            .failed => "",
        },
        .body = m.body,
        .edited = m.edited,
        .redacted = m.redacted,
        .name = Inbox.nameOf(members, m.sender) orelse design.localpart(m.sender),
        .msgtype = m.msgtype,
        .literal = m.literal,
        .rich = m.rich,
        .spoilers = .{ .segments = m.segments, .message = m.event_id orelse m.transaction_id orelse "", .revealed = if (actions) |a| &a.revealed else null },
        .message = m,
        .card = if (m.poll != null or m.location != null) .{ .message = m, .actions = actions } else null,
    }, avatars);
    if (live) |l| l.previews.view(c, sys, m, l.encrypted);
    if (live) |l| if (l.playback.canPlay(m)) {
        if (l.playback.view(c, sys, m)) action = .{ .save = m.media.? };
    };
    if (actions) |a| {
        if (user_hit) |hit| {
            a.showUser(m.sender, hit.menu);
            // The owner has already looked in this frame.
            c.changed = true;
        }
        if (m.delivery == .failed) _ = a.failedMessage(c, sys, m, false);
        a.pills(c, sys, m);
        a.trigger(c, sys, m);
        a.hover(c, sys, col, m, top);
    }
    col.end();
    return action;
}

/// Set when the avatar or name was pressed, or asked for its menu.
fn renderReplyRow(c: *ui.Context, sys: design.System, rep: Reply, avatars: ?*Avatars) ?struct { menu: ?ui.Rect } {
    var hit = false;
    var menu: ?ui.Rect = null;
    const tk = sys.tokens;
    const row = ui.div(c).row().wFull().gap(8);
    if (sys.chat.avatars) {
        const av = ui.div(c).size(26, 26).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center().control();
        hit = c.interact(av.index, .{}).clicked;
        ui.access.hide(c, av.index);
        if (avatars) |a| a.view(c, av, rep.sender, rep.initials, 26, sys.radius, 10) else ui.text(c, rep.initials, .{ .size = 10, .weight = .bold });
        av.end();
        menu = ContextMenu.asked(c, av);
    }
    {
        const col = ui.div(c).column().grow();
        const meta = ui.div(c).row().wFull().itemsCenter().gap(6);
        const author_style = sys.people.styleOf(rep.sender);
        const name_color = sys.roleColor(author_style.color);
        const sender = ui.div(c).row().h(design.space.target_min).itemsCenter().gap(4).control();
        if (c.interact(sender.index, .{ .focusable = true }).clicked) hit = true;
        c.addA11y(sender.index, .button, rep.label orelse design.localpart(rep.sender), "", false, true);
        if (author_style.icon) |kind| design.icon(c, @import("Moderation.zig").roleIconKind(kind), 12, if (author_style.color != null) name_color else tk.on_surface_variant);
        ui.text(c, rep.label orelse design.localpart(rep.sender), .{ .size = sys.size(.label), .weight = .semibold, .color = name_color, .truncate = .ellipsis });
        sender.end();
        menu = ContextMenu.asked(c, sender) orelse menu;
        if (rep.time.len > 0) ui.text(c, rep.time, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        if (rep.edited) {
            ui.text(c, sys.t("(edited)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        }
        if (rep.message) |m| design.trustChip(c, sys, m);
        meta.end();
        if (rep.redacted)
            ui.text(c, rep.body, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true })
        else if (rep.card) |card| {
            if (card.message.poll) |poll| Polls.card(c, sys, card.message, poll, card.actions) else Locations.card(c, sys, card.message, card.message.location.?, card.actions);
        } else MessageText.message(c, sys, .{ .body = rep.body, .name = rep.name, .msgtype = rep.msgtype, .literal = rep.literal, .rich = rep.rich, .spoilers = rep.spoilers }, .{ .size = sys.size(.label), .color = sys.theme.text }, 2);
        col.end();
    }
    row.end();
    return if (hit or menu != null) .{ .menu = menu } else null;
}
