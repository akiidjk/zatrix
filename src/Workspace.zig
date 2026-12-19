const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const Workspace = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Draft = struct {
    buffer: ui.TextBuffer = .{},
    pending_request: ?u64 = null,
    pending_text: ?[]u8 = null,

    fn clearPending(self: *Draft) void {
        if (self.pending_text) |txt| gpa.free(txt);
        self.pending_text = null;
        self.pending_request = null;
    }

    fn deinit(self: *Draft) void {
        self.clearPending();
        self.buffer.deinit();
    }
};

pub const RoomState = struct {
    scroll_id: u64 = 0,
    loaded_limit: usize = Inbox.Reader.default_page_size,
    anchor_id: u64 = 0,
    anchor_content_y: f32 = 0,
    loading_older_anchor: bool = false,
    has_seen_messages: bool = false,
    last_seen_key: ?[]u8 = null,
    known_last_key: ?[]u8 = null,
    unread_below_count: usize = 0,
    last_content_hash: u64 = 0,
    last_box_w: f32 = 0,

    fn replaceOwned(slot: *?[]u8, value: ?Text) void {
        if (slot.*) |old| gpa.free(old);
        slot.* = if (value) |v| gpa.dupe(u8, v) catch null else null;
    }

    fn setLastSeen(self: *RoomState, value: ?Text) void {
        replaceOwned(&self.last_seen_key, value);
    }

    fn setKnownLast(self: *RoomState, value: ?Text) void {
        replaceOwned(&self.known_last_key, value);
    }

    fn deinit(self: *RoomState) void {
        self.setLastSeen(null);
        self.setKnownLast(null);
    }
};

query: ui.TextBuffer = .{},
drafts: std.StringHashMapUnmanaged(Draft) = .empty,
room_states: std.StringHashMapUnmanaged(RoomState) = .empty,
seen_edit_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
worker: Inbox.Worker = .{},
reader: Inbox.Reader = .{},
selected: ?Text = null,
show_room: bool = false,
send_error: bool = false,
session_generation: u64 = 1,

fn draftEntryAlloc(self: *Workspace, room_id: Text) !*Draft {
    if (self.drafts.getPtr(room_id)) |entry| return entry;
    const key = try gpa.dupe(u8, room_id);
    errdefer gpa.free(key);
    try self.drafts.put(gpa, key, .{});
    return self.drafts.getPtr(key).?;
}

fn roomStateEntryAlloc(self: *Workspace, room_id: Text) !*RoomState {
    if (self.room_states.getPtr(room_id)) |entry| return entry;
    const key = try gpa.dupe(u8, room_id);
    errdefer gpa.free(key);
    try self.room_states.put(gpa, key, .{});
    return self.room_states.getPtr(key).?;
}

pub fn draftFor(self: *Workspace, room_id: Text) ?*ui.TextBuffer {
    const entry = self.draftEntryAlloc(room_id) catch return null;
    return &entry.buffer;
}

fn purgeEditId(c: *ui.Context, id: u64) void {
    if (id == 0) return;
    if (c.focus == id) c.focus = 0;
    if (c.edits.fetchRemove(id)) |kv| {
        var undo = kv.value.undo;
        undo.deinit(c.gpa);
    }
}

fn purgeScrollId(c: *ui.Context, id: u64) void {
    if (id == 0) return;
    _ = c.scroll.remove(id);
    _ = c.scroll_max.remove(id);
    _ = c.scroll_follow.remove(id);
    _ = c.scroll_seen.remove(id);
}

fn trackEditId(self: *Workspace, id: u64) void {
    if (id == 0) return;
    self.seen_edit_ids.put(gpa, id, {}) catch {};
}

fn clearBuffers(self: *Workspace, io: std.Io, c: ?*ui.Context) void {
    self.reader.deinit(io);
    self.worker.deinit(io);
    if (c) |ctx| {
        purgeEditId(ctx, self.query.last_id);
        var seen_iter = self.seen_edit_ids.keyIterator();
        while (seen_iter.next()) |id| purgeEditId(ctx, id.*);
    }
    self.seen_edit_ids.deinit(gpa);
    var rs_iter = self.room_states.iterator();
    while (rs_iter.next()) |entry| {
        if (c) |ctx| purgeScrollId(ctx, entry.value_ptr.scroll_id);
        gpa.free(entry.key_ptr.*);
        entry.value_ptr.deinit();
    }
    self.room_states.deinit(gpa);
    var iter = self.drafts.iterator();
    while (iter.next()) |entry| {
        if (c) |ctx| purgeEditId(ctx, entry.value_ptr.buffer.last_id);
        gpa.free(entry.key_ptr.*);
        entry.value_ptr.deinit();
    }
    self.drafts.deinit(gpa);
    if (self.selected) |id| gpa.free(id);
    self.query.deinit();
}

/// Resets workspace state for a new session, purging NanoUI composer undo history and
/// advancing the composer session generation so old edits cannot leak across sign-out.
pub fn resetSession(self: *Workspace, io: std.Io, c: ?*ui.Context) void {
    const next_gen = self.session_generation + 1;
    self.clearBuffers(io, c);
    self.* = .{ .session_generation = next_gen };
}

pub fn deinit(self: *Workspace, io: std.Io) void {
    self.clearBuffers(io, null);
    self.* = .{};
}

fn select(self: *Workspace, io: std.Io, id: ?Text) void {
    const next = if (id) |key| gpa.dupe(u8, key) catch {
        self.reader.failed = true;
        return;
    } else null;
    self.reader.deinit(io);
    if (self.selected) |old| gpa.free(old);
    self.selected = next;
    if (next) |key| {
        if (self.room_states.getPtr(key)) |rs| {
            self.reader.setLimit(rs.loaded_limit);
        }
    }
    self.reader.dirty = next != null;
    self.send_error = false;
}

fn messageKey(buf: *[64]u8, m: Inbox.Message, idx: usize) Text {
    if (m.transaction_id) |txn_id| return txn_id;
    if (m.event_id) |eid| return eid;
    return std.fmt.bufPrint(buf, "msg:{d}", .{idx}) catch "msg";
}

fn hashMessages(messages: []const Inbox.Message) u64 {
    var hasher = std.hash.Wyhash.init(messages.len);
    for (messages) |m| {
        if (m.event_id) |eid| hasher.update(eid);
        if (m.transaction_id) |txn| hasher.update(txn);
        hasher.update(m.sender);
        hasher.update(&.{0});
        hasher.update(m.body);
        hasher.update(&.{@backingInt(m.delivery)});
    }
    return hasher.final();
}

fn renderSectionDivider(c: *ui.Context, key_str: Text, label: Text, emphasized: bool) void {
    ui.key(c, key_str);
    const bar = ui.div(c).row().wFull().itemsCenter().gap(10).py(12);
    defer bar.end();
    ui.div(c).grow().h(1).bg(if (emphasized) c.theme.accent else c.theme.border).end();
    ui.text(c, label, .{
        .size = 12,
        .weight = if (emphasized) .semibold else .medium,
        .color = if (emphasized) c.theme.text else c.theme.muted,
    });
    ui.div(c).grow().h(1).bg(if (emphasized) c.theme.accent else c.theme.border).end();
}

fn viewTimeline(self: *Workspace, c: *ui.Context, room: Inbox.Room, messages: []const Inbox.Message, allow_load_older: bool) void {
    const rs = self.roomStateEntryAlloc(room.id) catch {
        const scroll_id = ui.scrollBox(c, .{
            .width = .fill,
            .grow = 1,
            .follow_end = true,
            .padding = .all(22),
            .gap = 0,
        }, c.print("timeline:{d}:{s}", .{ self.session_generation, room.id }));
        defer ui.end(c);
        _ = scroll_id;
        if (messages.len == 0 and !self.reader.failed) ui.text(c, "No recent messages", .{ .color = c.theme.muted });
        return;
    };

    const scroll_key = c.print("timeline:{d}:{s}", .{ self.session_generation, room.id });
    const scroll_id = ui.scrollBox(c, .{
        .width = .fill,
        .grow = 1,
        .follow_end = true,
        .padding = .all(22),
        .gap = 0,
    }, scroll_key);
    rs.scroll_id = scroll_id;

    const prev_box_rect = c.rects.get(scroll_id);
    const prev_scroll = ui.scrollOffset(c, scroll_id, .y);
    const prev_max = ui.scrollMax(c, scroll_id);
    const at_end = ui.scrollAtEnd(c, scroll_id);
    const layout_scroll = c.scroll_seen.get(scroll_id) orelse prev_scroll;

    // Preserve the reading anchor when older history is prepended or content above the viewport
    // changes height. Using content coordinates (rel_y + layout_scroll) keeps user wheel scrolling
    // completely separate from layout shifts so we never fight the user or oscillate.
    if (self.reader.failed and !self.reader.loading_older) rs.loading_older_anchor = false;
    var adjusted = false;
    if (rs.anchor_id != 0 and prev_box_rect != null and (!at_end or rs.loading_older_anchor)) {
        if (c.rects.get(rs.anchor_id)) |anchor_rect| {
            const new_content_y = (anchor_rect.y - prev_box_rect.?.y) + layout_scroll;
            const delta = new_content_y - rs.anchor_content_y;
            if (@abs(delta) > 0.5) {
                const desired_scroll = prev_scroll + delta;
                const clamped_scroll = @max(0, desired_scroll);
                ui.setScrollOffset(c, scroll_id, .y, clamped_scroll);
                rs.anchor_content_y = new_content_y;
                if (!self.reader.loading_older) rs.loading_older_anchor = false;
                adjusted = true;
                c.frameIn(0);
            }
        }
    }

    const content_hash = hashMessages(messages);
    const box_w: f32 = if (prev_box_rect) |r| r.w else 0;
    if (rs.anchor_id != 0 and (!at_end or rs.loading_older_anchor)) {
        if (content_hash != rs.last_content_hash or (box_w > 0 and rs.last_box_w > 0 and @abs(box_w - rs.last_box_w) > 0.5)) {
            c.frameIn(0);
        }
    }
    rs.last_content_hash = content_hash;
    rs.last_box_w = box_w;

    var newest_buf: [64]u8 = undefined;
    var unread_boundary_idx: ?usize = null;
    if (messages.len == 0) {
        rs.has_seen_messages = false;
        rs.unread_below_count = 0;
        rs.setLastSeen(null);
        rs.setKnownLast(null);
    } else {
        const newest_key = messageKey(&newest_buf, messages[messages.len - 1], messages.len - 1);
        if (!rs.has_seen_messages or (at_end and !rs.loading_older_anchor)) {
            rs.has_seen_messages = true;
            rs.unread_below_count = 0;
            rs.setLastSeen(newest_key);
            rs.setKnownLast(newest_key);
        } else {
            if (rs.last_seen_key) |seen_key| {
                var key_buf: [64]u8 = undefined;
                for (messages, 0..) |m, idx| {
                    if (std.mem.eql(u8, messageKey(&key_buf, m, idx), seen_key)) {
                        var new_synced: usize = 0;
                        var first_new: ?usize = null;
                        for (messages[idx + 1 ..], idx + 1..) |later, later_idx| {
                            if (later.delivery == .synced) {
                                if (first_new == null) first_new = later_idx;
                                new_synced += 1;
                            }
                        }
                        unread_boundary_idx = first_new;
                        rs.unread_below_count = new_synced;
                        break;
                    }
                }
            }
            if (rs.known_last_key == null or !std.mem.eql(u8, rs.known_last_key.?, newest_key)) {
                rs.setKnownLast(newest_key);
            }
        }
    }

    if (allow_load_older and (self.reader.has_older or self.reader.loading_older)) {
        ui.key(c, "load-older");
        const top_bar = ui.div(c).row().wFull().h(36).itemsCenter().justifyCenter().pb(6);
        if (self.reader.loading_older) {
            ui.text(c, "Loading older messages…", .{ .size = 13, .color = c.theme.muted });
        } else if (design.link(c, "Load older messages")) {
            if (self.reader.loadOlder()) {
                rs.loaded_limit = self.reader.limit;
                rs.loading_older_anchor = true;
                c.changed = true;
            }
        }
        top_bar.end();
    }

    if (messages.len == 0 and !self.reader.failed) {
        ui.text(c, if (self.reader.job != null) "Loading messages…" else "No recent messages", .{ .color = c.theme.muted });
    }

    var next_anchor_id: u64 = 0;
    var next_anchor_content_y: f32 = 0;
    for (messages, 0..) |m, idx| {
        const date_changed = blk: {
            const ts = m.timestamp_ms orelse break :blk false;
            if (idx == 0) break :blk true;
            const prev_ts = messages[idx - 1].timestamp_ms orelse break :blk true;
            break :blk Inbox.utcDay(ts) != Inbox.utcDay(prev_ts);
        };
        if (date_changed) {
            const day = Inbox.utcDay(m.timestamp_ms.?);
            var date_buf: [14]u8 = undefined;
            const label = Inbox.formatUtcDate(day, &date_buf);
            renderSectionDivider(c, c.print("date:{d}", .{day}), label, false);
        }

        const is_unread_boundary = unread_boundary_idx != null and unread_boundary_idx.? == idx;
        if (is_unread_boundary) {
            renderSectionDivider(c, "unread-boundary", "New messages", true);
        }

        const grouped = blk: {
            if (idx == 0 or date_changed or is_unread_boundary) break :blk false;
            const prev = messages[idx - 1];
            if (prev.delivery != .synced or m.delivery != .synced) break :blk false;
            if (!std.mem.eql(u8, prev.sender, m.sender)) break :blk false;
            const prev_ts = prev.timestamp_ms orelse break :blk false;
            const curr_ts = m.timestamp_ms orelse break :blk false;
            break :blk curr_ts >= prev_ts and (curr_ts - prev_ts) <= Inbox.group_window_ms;
        };

        var key_buf: [64]u8 = undefined;
        const row_key = messageKey(&key_buf, m, idx);
        ui.key(c, row_key);
        const top_pad: f32 = if (idx == 0 or date_changed or is_unread_boundary) 0 else if (grouped) 4 else 18;
        const item = ui.div(c).column().wFull().pt(top_pad);
        // Anchor the inner row (excluding `top_pad`) so prepend/group-spacing transitions never shift text.
        const row = ui.div(c).row().wFull().gap(14);
        const row_id = row.c.node(row.index).id;
        if (!grouped) {
            const avatar = ui.div(c).size(38, 38).roundedFull().bg(c.theme.surface_hover).center();
            ui.text(c, initial(m.sender), .{ .weight = .bold });
            avatar.end();
            const block = ui.div(c).column().grow().gap(6);
            const meta = ui.div(c).row().wFull().itemsCenter().gap(10);
            ui.text(c, m.sender, .{ .size = 14, .weight = .semibold, .truncate = .ellipsis });
            const status_label = switch (m.delivery) {
                .synced => c.print("{s} UTC", .{m.time}),
                .pending => "Sending…",
                .queued_offline => "Queued offline",
                .sent => "Sent",
                .failed => "Failed to send",
            };
            ui.text(c, status_label, .{ .size = 12, .color = if (m.delivery == .failed) c.theme.text else c.theme.muted });
            if (m.delivery == .failed) {
                if (m.transaction_id) |txn_id| {
                    ui.key(c, txn_id);
                    if (design.link(c, "Dismiss")) {
                        if (self.worker.dismissOutbox(txn_id)) c.changed = true;
                    }
                }
            }
            meta.end();
            ui.text(c, m.body, .{ .size = 15, .wrap = true });
            block.end();
        } else {
            ui.div(c).w(38).h(1).end();
            const block = ui.div(c).column().grow();
            ui.text(c, m.body, .{ .size = 15, .wrap = true });
            block.end();
        }
        row.end();
        item.end();

        if (!adjusted and next_anchor_id == 0 and prev_box_rect != null and (!at_end or rs.loading_older_anchor)) {
            if (c.rects.get(row_id)) |rr| {
                if (rr.y + rr.h > prev_box_rect.?.y) {
                    next_anchor_id = row_id;
                    next_anchor_content_y = (rr.y - prev_box_rect.?.y) + layout_scroll;
                }
            }
        }
    }
    ui.end(c);

    if (at_end and !rs.loading_older_anchor) {
        rs.anchor_id = 0;
    } else if (!adjusted and next_anchor_id != 0) {
        rs.anchor_id = next_anchor_id;
        rs.anchor_content_y = next_anchor_content_y;
    } else if (rs.anchor_id == 0 and prev_max > 0) {
        // Schedule one immediate frame so a fresh scroll-up transition captures its reading anchor.
        c.frameIn(0);
    }

    if (!at_end and prev_max > 0) {
        const jump_bar = ui.div(c).row().wFull().center().px(18).py(6).bg(c.theme.surface);
        const jump_label = if (rs.unread_below_count > 0)
            c.print("Jump to latest ({d} new)", .{rs.unread_below_count})
        else
            "Jump to latest";
        if (ui.button(c, jump_label, .{ .size = 13, .focusable = true }).clicked) {
            ui.scrollToEnd(c, scroll_id);
            rs.anchor_id = 0;
            rs.loading_older_anchor = false;
            rs.unread_below_count = 0;
            if (messages.len > 0) {
                var last_buf: [64]u8 = undefined;
                rs.setLastSeen(messageKey(&last_buf, messages[messages.len - 1], messages.len - 1));
            }
            c.changed = true;
        }
        jump_bar.end();
    }
}

fn initial(name: Text) Text {
    if (name.len == 0) return "#";
    const start: usize = if (name.len > 1 and name[0] == '@') 1 else 0;
    const len = std.unicode.utf8ByteSequenceLength(name[start]) catch return "#";
    return name[start..@min(name.len, start + len)];
}

fn applyDraftAcknowledgements(self: *Workspace) bool {
    var any = false;
    var completed = self.worker.takeCompletedCommands();
    defer Inbox.Worker.freeCommandList(&completed);
    for (completed.items) |cmd| {
        if (cmd != .enqueue) continue;
        const e = cmd.enqueue;
        var iter = self.drafts.valueIterator();
        while (iter.next()) |draft| {
            if (draft.pending_request != e.request_id) continue;
            if (e.status == .acked) {
                if (draft.pending_text) |submitted| {
                    if (std.mem.eql(u8, draft.buffer.text(), submitted)) {
                        draft.buffer.set("");
                    }
                }
                self.send_error = false;
            } else {
                // Keep draft.buffer intact so user text is never lost on SQLite failure.
                self.send_error = true;
            }
            draft.clearPending();
            any = true;
            break;
        }
    }
    if (self.worker.storage_failed) {
        // Unconditionally unlock any remaining pending drafts on storage failure, even if
        // an allocation prevented copying their failure receipts, while keeping draft text intact.
        var iter = self.drafts.valueIterator();
        while (iter.next()) |draft| {
            if (draft.pending_request != null) {
                draft.clearPending();
                self.send_error = true;
                any = true;
            }
        }
    }
    return any;
}

pub fn pollWorker(self: *Workspace, io: std.Io, root: Text, session: *@import("matrix").auth.Session, store: SecretStore, remembered: bool) ?Text {
    const worker_changed = self.worker.poll(io, root, session, store, remembered);
    const drafts_changed = self.applyDraftAcknowledgements();
    if (worker_changed or drafts_changed) self.reader.dirty = true;
    return self.worker.invalid_reason;
}

pub fn view(self: *Workspace, c: *ui.Context, system: design.System, io: std.Io, root: Text, session: ?*const @import("matrix").auth.Session) void {
    const compact = c.size.w < 700;
    const rooms = if (session == null) &sample_rooms else self.worker.rooms.items;
    const active: ?Inbox.Room = for (rooms) |room| {
        if (std.mem.eql(u8, self.selected orelse "", room.id)) break room;
    } else if (rooms.len > 0) rooms[0] else null;
    if (active) |room| {
        if (!std.mem.eql(u8, self.selected orelse "", room.id)) self.select(io, room.id);
    } else if (self.selected != null) self.select(io, null);
    if (session) |s| if (self.selected) |id| self.reader.poll(io, root, s, id, self.worker.offline);

    if (self.worker.hasPendingCommands()) {
        c.frameIn(0.01);
    } else if (self.reader.job != null or self.worker.isBusy()) {
        c.frameIn(if (self.reader.job != null or !self.worker.ready) 0.05 else 0.25);
    }
    if (self.worker.storage_failed or self.worker.offline) {
        const alert = ui.div(c).row().wFull().itemsCenter().gap(10).px(18);
        ui.text(c, if (self.worker.storage_failed) "Local storage unavailable" else "Offline — showing cached rooms", .{ .size = 14 });
        if (design.link(c, "Retry")) {
            self.worker.retry();
            self.reader.dirty = true;
            c.changed = true;
        }
        alert.end();
    }
    if (self.worker.save_warning) {
        const notice = ui.div(c).row().wFull().itemsCenter().gap(10).px(18);
        ui.text(c, session_mod.save_warning_message, .{ .size = 13, .color = c.theme.muted });
        notice.end();
    }
    const body = ui.div(c).row().wFull().grow();
    defer body.end();
    if (!compact or !self.show_room or active == null) {
        const side = ui.div(c).column().w(if (compact) c.size.w else 282).hFull().bg(c.theme.surface).p(16).gap(16);
        defer side.end();
        {
            const heading = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            ui.text(c, "Conversations", .{ .size = 20, .weight = .bold });
            ui.text(c, c.print("{d}", .{rooms.len}), .{ .color = c.theme.muted, .size = 14 });
            heading.end();
        }
        _ = ui.textField(c, &self.query, .{ .placeholder = "Find a room", .width = .fill, .size = system.control });
        self.trackEditId(self.query.last_id);
        const list = ui.div(c).column().wFull().grow().scrollY().gap(4);
        var count: usize = 0;
        for (rooms) |room| {
            if (std.ascii.findIgnoreCase(room.title, self.query.text()) == null) continue;
            count += 1;
            const current = std.mem.eql(u8, self.selected orelse "", room.id);
            ui.key(c, room.id);
            const row = ui.div(c).wFull().p(10).rounded(system.radius).clip().bg(if (current) c.theme.surface_hover else c.theme.surface).hover(c.theme.surface_hover);
            design.room(c, initial(room.title), room.title, room.notification_count, room.highlight_count);
            row.end();
            if (row.clicked()) {
                self.select(io, room.id);
                self.show_room = true;
                c.changed = true;
            }
        }
        if (count == 0) ui.text(c, if (rooms.len > 0) "No matching rooms" else if (self.worker.rooms.items.len == 0 and self.worker.isBusy() and !self.worker.ready) "Loading rooms…" else "No joined rooms", .{ .color = c.theme.muted });
        list.end();
        ui.divider(c);
        ui.text(c, if (session == null) "Preview" else if (self.worker.storage_failed) "Storage unavailable" else if (self.worker.offline) "Offline" else if (self.reader.failed) "Showing cached messages" else if (self.worker.ready) "Synced" else "Syncing…", .{ .color = c.theme.muted, .size = 13 });
        if (compact) return;
    }
    if (!compact) ui.div(c).w(1).hFull().bg(c.theme.border).end();
    const chat = ui.div(c).column().grow().hFull().clip();
    defer chat.end();
    const room = active orelse {
        const empty = ui.div(c).sizeFull().center();
        ui.text(c, "Your conversations will appear here", .{ .color = c.theme.muted });
        empty.end();
        return;
    };
    const header = ui.div(c).row().wFull().itemsCenter().gap(12).px(22).py(18);
    if (compact and design.link(c, "Rooms")) self.show_room = false;
    ui.text(c, room.title, .{ .weight = .bold, .size = 20, .truncate = .ellipsis });
    ui.spacer(c);
    const room_status = if (session == null) "Preview" else if (room.encrypted) "Encrypted · Read only" else "Unencrypted";
    ui.text(c, room_status, .{ .size = 13, .color = c.theme.muted });
    header.end();
    ui.divider(c);
    if (self.reader.failed) {
        const warning = ui.div(c).row().wFull().itemsCenter().px(18).gap(8);
        ui.text(c, "Could not refresh messages", .{ .size = 14 });
        if (design.link(c, "Reload")) {
            self.reader.dirty = true;
            c.changed = true;
        }
        warning.end();
    }
    const messages: []const Inbox.Message = if (session != null) self.reader.messages.items else if (std.mem.eql(u8, room.id, "design")) &sample_messages else &.{.{ .sender = "@morgan:example.org", .time = "10:24", .body = "Encrypted message" }};
    self.viewTimeline(c, room, messages, session != null);
    ui.divider(c);
    const composer = ui.div(c).column().wFull().px(18).py(12).gap(6).bg(c.theme.surface);
    defer composer.end();
    if (session == null) {
        ui.text(c, if (room.encrypted) "Encrypted rooms are read-only until E2EE is available" else "Preview mode — sign in to send messages", .{ .size = 13, .color = c.theme.muted, .wrap = true });
    } else if (room.encrypted) {
        ui.text(c, "Encrypted rooms are read-only until E2EE is available", .{ .size = 13, .color = c.theme.muted, .wrap = true });
    } else if (self.draftEntryAlloc(room.id) catch null) |draft| {
        if (self.worker.storage_failed) {
            ui.text(c, "Local storage unavailable — cannot queue messages.", .{ .size = 12, .color = c.theme.text });
        } else if (self.send_error) {
            ui.text(c, "Could not queue message. Check your text and try again.", .{ .size = 12, .color = c.theme.text });
        }
        const bar = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer bar.end();
        ui.key(c, c.print("composer:{d}:{s}", .{ self.session_generation, room.id }));
        const submitted = ui.textField(c, &draft.buffer, .{
            .placeholder = "Write a message",
            .width = .fill,
            .size = system.control,
            .multiline = true,
        }).submitted;
        self.trackEditId(draft.buffer.last_id);
        const clicked = ui.button(c, "Send", .{ .variant = .primary, .size = system.control, .focusable = true }).clicked;
        if (submitted or clicked) {
            const text = draft.buffer.text();
            if (std.mem.trim(u8, text, " \t\r\n").len > 0 and draft.pending_request == null) {
                if (self.worker.storage_failed) {
                    self.send_error = true;
                } else if (gpa.dupe(u8, text)) |copy| {
                    if (self.worker.enqueueText(room.id, text)) |req_id| {
                        draft.pending_request = req_id;
                        draft.pending_text = copy;
                        self.send_error = false;
                    } else {
                        gpa.free(copy);
                        self.send_error = true;
                    }
                } else |_| {
                    self.send_error = true;
                }
                c.changed = true;
            }
        }
    }
}

const sample_rooms = [_]Inbox.Room{
    .{ .id = "design", .title = "Zatrix design", .notification_count = 3, .highlight_count = 1 },
    .{ .id = "dev", .title = "Engineering", .encrypted = true },
    .{ .id = "m", .title = "Morgan", .notification_count = 2 },
    .{ .id = "general", .title = "General" },
    .{ .id = "docs", .title = "Documentation" },
};
const sample_messages = [_]Inbox.Message{
    .{ .event_id = "$s1", .sender = "@morgan:example.org", .time = "23:52", .timestamp_ms = 1_700_005_920_000, .body = "I put the first set of sketches in the design room." },
    .{ .event_id = "$s2", .sender = "@morgan:example.org", .time = "23:54", .timestamp_ms = 1_700_006_040_000, .body = "Consecutive notes from the same author group tightly while keeping the message body aligned." },
    .{ .event_id = "$s3", .sender = "@alex:example.org", .time = "00:06", .timestamp_ms = 1_700_006_760_000, .body = "The narrow layout looks good.\nCan we keep the room search visible when the window gets smaller?" },
    .{ .event_id = "$s4", .sender = "@morgan:example.org", .time = "00:08", .timestamp_ms = 1_700_006_880_000, .body = "Yes. The room list gets its own view on small screens." },
    .{ .event_id = "$s5", .sender = "@sam:example.org", .time = "00:21", .timestamp_ms = 1_700_007_660_000, .body = "I tried the Paper theme this morning. It works well in daylight and high-contrast rooms." },
    .{ .event_id = "$s6", .sender = "@alex:example.org", .time = "00:32", .timestamp_ms = 1_700_008_320_000, .body = "Let’s compare both versions at the next design review." },
};

test "timeline keeps anchored message steady when an above-viewport message expands" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [24]Inbox.Message = undefined,
        expanded: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            if (self.expanded) {
                self.messages[2].body = "Expanded multiline media preview placeholder.\nLine 2 with extra details about the attachment.\nLine 3 describing dimensions and layout metrics.\nLine 4 confirming anchor preservation.\nLine 5 keeping the reading position steady.\nLine 6 preventing any viewport jump.\nLine 7 testing variable height growth.\nLine 8 ending the expanded block.";
            } else {
                self.messages[2].body = "Short placeholder";
            }
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, .{ .id = "!var:test", .title = "Var" }, &self.messages, false);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [24][16]u8 = undefined;
    for (0..24) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$v_{d:0>2}", .{i});
        scene.messages[i] = .{
            .sender = if (i % 2 == 0) "@alice:test" else "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 120_000,
            .body = if (i == 2) "Short placeholder" else if (i == 12) "Anchor message body" else "Row content for scrolling",
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!var:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;

    // Scroll so "Anchor message body" (index 12) sits near the top/middle of the viewport,
    // with message index 2 strictly above the viewport.
    const anchor_at_end = tester.findText("Anchor message body") orelse return error.TextNotFound;
    const cur_scroll = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    const desired_scroll = @max(0, cur_scroll + (anchor_at_end.y - (box_rect.y + 80)));
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, desired_scroll);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    const above_before = tester.findText("Short placeholder") orelse return error.TextNotFound;
    try std.testing.expect(above_before.y + above_before.h < box_rect.y);
    const anchor_before = tester.findText("Anchor message body") orelse return error.TextNotFound;

    // Expand message 2 above the viewport from 1 line to 8 lines.
    scene.expanded = true;
    tester.settle(0.2);

    const anchor_after = tester.findText("Anchor message body") orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after.y - anchor_before.y) <= 2.0);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
}
