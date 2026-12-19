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
    following: bool = true,
    anchor_body_id: u64 = 0,
    anchor_content_y: f32 = 0,
    anchor_viewport_y: f32 = 0,
    anchor_pos: ?i64 = null,
    was_overscrolling: bool = false,
    loading_older_anchor: bool = false,
    older_load_settled: bool = false,
    has_seen_messages: bool = false,
    last_seen_pos: ?i64 = null,
    unread_below_count: usize = 0,
    last_content_hash: u64 = 0,
    last_box_w: f32 = 0,
    last_window_w: f32 = 0,
    last_show_load_older: bool = false,

    fn pinnedMinPos(self: *const RoomState) ?i64 {
        if (self.following) return null;
        const unread_pin: ?i64 = self.last_seen_pos orelse if (self.has_seen_messages) @as(i64, 0) else null;
        if (self.anchor_pos) |a| {
            if (unread_pin) |s| return @min(a, s);
            return a;
        }
        return unread_pin;
    }
};

query: ui.TextBuffer = .{},
drafts: std.StringHashMapUnmanaged(Draft) = .empty,
room_states: std.StringHashMapUnmanaged(RoomState) = .empty,
seen_edit_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
seen_scroll_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
worker: Inbox.Worker = .{},
reader: Inbox.Reader = .{},
selected: ?Text = null,
pending_select: ?[]u8 = null,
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
    _ = c.overscroll.remove(id);
    if (c.scrollbar_drag) |d| {
        if (d.id == id) c.scrollbar_drag = null;
    }
}

fn trackEditId(self: *Workspace, id: u64) void {
    if (id == 0) return;
    self.seen_edit_ids.put(gpa, id, {}) catch {};
}

fn trackScrollId(self: *Workspace, id: u64) void {
    if (id == 0) return;
    self.seen_scroll_ids.put(gpa, id, {}) catch {};
}

fn clearBuffers(self: *Workspace, io: std.Io, c: ?*ui.Context) void {
    self.reader.deinit(io);
    self.worker.deinit(io);
    if (c) |ctx| {
        purgeEditId(ctx, self.query.last_id);
        var seen_iter = self.seen_edit_ids.keyIterator();
        while (seen_iter.next()) |id| purgeEditId(ctx, id.*);
        var scroll_iter = self.seen_scroll_ids.keyIterator();
        while (scroll_iter.next()) |id| purgeScrollId(ctx, id.*);
    }
    self.seen_edit_ids.deinit(gpa);
    self.seen_scroll_ids.deinit(gpa);
    var rs_iter = self.room_states.iterator();
    while (rs_iter.next()) |entry| {
        if (c) |ctx| purgeScrollId(ctx, entry.value_ptr.scroll_id);
        gpa.free(entry.key_ptr.*);
    }
    self.room_states.deinit(gpa);
    var iter = self.drafts.iterator();
    while (iter.next()) |entry| {
        if (c) |ctx| purgeEditId(ctx, entry.value_ptr.buffer.last_id);
        gpa.free(entry.key_ptr.*);
        entry.value_ptr.deinit();
    }
    self.drafts.deinit(gpa);
    if (self.pending_select) |id| gpa.free(id);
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
            self.reader.setPinnedMinPos(rs.pinnedMinPos());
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

fn queueSelect(self: *Workspace, id: Text) void {
    const copy = gpa.dupe(u8, id) catch return;
    if (self.pending_select) |old| gpa.free(old);
    self.pending_select = copy;
}

/// Returns the vertical scroll offset that produced the current `c.rects` entries,
/// accounting for NanoUI's retained wheel fast path (`c.retain.scroll_offsets`) and overscroll.
fn rectScrollOffset(c: *const ui.Context, id: u64) f32 {
    var retained_y: ?f32 = null;
    for (c.retain.scroll_offsets.items) |saved| {
        if (saved.id == id) {
            retained_y = saved.y;
            break;
        }
    }
    const base = retained_y orelse c.scroll_seen.get(id) orelse ui.scrollOffset(c, id, .y);
    return base + (c.overscroll.get(id) orelse 0);
}

/// Ensures retained wheel scroll frames cannot leave the "Jump to latest" bar stale when
/// crossing the end-of-timeline boundary in an otherwise idle room.
pub fn afterFrame(self: *Workspace, c: *ui.Context) void {
    const id = self.selected orelse return;
    const rs = self.room_states.getPtr(id) orelse return;
    if (rs.scroll_id == 0) return;
    const max_s = ui.scrollMax(c, rs.scroll_id);
    if (max_s <= 0) return;
    const at_end_now = ui.scrollAtEnd(c, rs.scroll_id);
    if (c.stats.retained) {
        if (at_end_now != rs.following) {
            c.retain.scroll_scene_ok = false;
            c.frameIn(0);
        }
    } else if (rs.following or ui.scrollOffset(c, rs.scroll_id, .y) >= max_s - 120) {
        // Near or at the end, the next wheel notch can cross the Jump-to-latest threshold;
        // build directly on that scroll event instead of serving a stale retained scene.
        c.retain.scroll_scene_ok = false;
    }
}

fn viewTimeline(self: *Workspace, c: *ui.Context, room: Inbox.Room, messages: []const Inbox.Message, allow_load_older: bool, current_user: ?Text) void {
    // While switching rooms, doing an initial load, or recovering from a failed initial read,
    // keep the placeholder outside the room's `scrollBox` so NanoUI never clamps the room's
    // saved scroll offset to 0 or wipes its unread watermark.
    if (allow_load_older and messages.len == 0 and (self.reader.job != null or self.reader.dirty or self.reader.failed)) {
        const loading = ui.div(c).column().wFull().grow().p(22);
        if (!self.reader.failed) {
            ui.text(c, "Loading messages…", .{ .color = c.theme.muted });
        }
        loading.end();
        return;
    }

    var fallback_state: RoomState = .{};
    const rs: *RoomState = self.roomStateEntryAlloc(room.id) catch &fallback_state;

    const scroll_key = c.print("timeline:{d}:{s}", .{ self.session_generation, room.id });
    const scroll_id = ui.scrollBox(c, .{
        .width = .fill,
        .grow = 1,
        .follow_end = true,
        .padding = .all(22),
        .gap = 0,
    }, scroll_key);
    rs.scroll_id = scroll_id;
    self.trackScrollId(scroll_id);

    const prev_box_rect = c.rects.get(scroll_id);
    const prev_scroll = ui.scrollOffset(c, scroll_id, .y);
    const prev_max = ui.scrollMax(c, scroll_id);
    const at_end_geom = ui.scrollAtEnd(c, scroll_id);
    const rect_scroll = rectScrollOffset(c, scroll_id);
    const dragging_thumb = if (c.scrollbar_drag) |d| d.id == scroll_id else false;
    const overscrolling = @abs(c.overscroll.get(scroll_id) orelse 0) > 0.05;
    const box_w: f32 = if (prev_box_rect) |r| r.w else 0;
    const win_w: f32 = c.size.w;
    const width_changed = (box_w > 0 and rs.last_box_w > 0 and @abs(box_w - rs.last_box_w) > 0.5) or
        (win_w > 0 and rs.last_window_w > 0 and @abs(win_w - rs.last_window_w) > 0.5);

    if (!self.reader.loading_older and !self.reader.failed and rs.loaded_limit != self.reader.limit and allow_load_older) {
        rs.loaded_limit = self.reader.limit;
    }
    if (self.reader.failed and !self.reader.loading_older) {
        rs.loading_older_anchor = false;
        rs.older_load_settled = false;
    }

    // While actively scrubbing the scrollbar or rubber-banding, discard the old anchor so we
    // recapture cleanly from the user's final position without applying a stale pre-gesture delta.
    const settling_overscroll = !overscrolling and rs.was_overscrolling;
    if (dragging_thumb or overscrolling) {
        rs.anchor_body_id = 0;
    }
    rs.was_overscrolling = overscrolling;
    if (settling_overscroll) {
        rs.anchor_body_id = 0;
        c.frameIn(0);
    }

    // Run anchor compensation BEFORE considering `rs.following = true`, so a layout clamp
    // (e.g. widening the window and shortening wrapped messages above the viewport) pulls the
    // offset back to the anchored message instead of erasing the anchor and unread boundary.
    // Preserve any user wheel delta (`prev_scroll - scroll_seen`) that arrived after the last
    // full layout so anchor compensation never undoes concurrent wheel input.
    var adjusted = false;
    if (rs.anchor_body_id != 0 and prev_box_rect != null and (!rs.following or rs.loading_older_anchor) and !dragging_thumb and !overscrolling and !settling_overscroll) {
        if (c.rects.get(rs.anchor_body_id)) |anchor_rect| {
            const new_content_y = (anchor_rect.y - prev_box_rect.?.y) + rect_scroll;
            const delta = new_content_y - rs.anchor_content_y;
            if (@abs(delta) > 0.5) {
                const layout_scroll = c.scroll_seen.get(scroll_id) orelse prev_scroll;
                const user_wheel_delta = prev_scroll - layout_scroll;
                const desired_scroll = @max(0, new_content_y - rs.anchor_viewport_y + user_wheel_delta);
                if (@abs(desired_scroll - prev_scroll) > 0.5) {
                    ui.setScrollOffset(c, scroll_id, .y, desired_scroll);
                    c.scroll_follow.put(c.gpa, scroll_id, false) catch {};
                    adjusted = true;
                    c.frameIn(0);
                }
                rs.anchor_content_y = new_content_y;
                rs.anchor_viewport_y = new_content_y - desired_scroll;
            }
        }
    }

    // Keep explicit follow intent synchronized with NanoUI's `scroll_follow`.
    if (adjusted or (prev_max > 0 and !at_end_geom)) {
        rs.following = false;
    } else if (at_end_geom and !rs.loading_older_anchor) {
        if (rs.following or !width_changed) {
            rs.following = true;
            c.scroll_follow.put(c.gpa, scroll_id, true) catch {};
        }
    }
    const at_end = rs.following;

    // Always complete `loading_older_anchor` after one post-load layout pass (even on 0-delta or missing anchor).
    if (rs.loading_older_anchor and !self.reader.loading_older) {
        if (rs.older_load_settled or adjusted) {
            rs.loading_older_anchor = false;
            rs.older_load_settled = false;
        } else {
            rs.older_load_settled = true;
            c.frameIn(0);
        }
    }

    const show_load_older = allow_load_older and (self.reader.has_older or self.reader.loading_older);
    const show_history_start = allow_load_older and !show_load_older and rs.loaded_limit > Inbox.Reader.default_page_size and messages.len > 0;
    const content_hash = hashMessages(messages);
    if (rs.anchor_body_id != 0 and (!at_end or rs.loading_older_anchor) and !dragging_thumb) {
        if (content_hash != rs.last_content_hash or width_changed or show_load_older != rs.last_show_load_older) {
            c.frameIn(0);
        }
    }
    rs.last_content_hash = content_hash;
    rs.last_box_w = box_w;
    rs.last_window_w = win_w;
    rs.last_show_load_older = show_load_older;

    // Unread tracking by monotonic synced SQLite `position` (zero allocations, survives reconciliation
    // and window eviction, and never counts local outbox echoes or the user's own sends as unread).
    var unread_boundary_idx: ?usize = null;
    var latest_synced_pos: ?i64 = null;
    for (messages) |m| {
        if (m.delivery == .synced) {
            if (m.position) |pos| {
                if (latest_synced_pos == null or pos > latest_synced_pos.?) latest_synced_pos = pos;
            }
        }
    }
    if (messages.len == 0) {
        if (!allow_load_older or (!self.reader.dirty and self.reader.job == null and !self.reader.failed)) {
            rs.has_seen_messages = false;
            rs.unread_below_count = 0;
            rs.last_seen_pos = null;
        }
    } else if (!rs.has_seen_messages or (at_end and !rs.loading_older_anchor)) {
        rs.has_seen_messages = true;
        rs.unread_below_count = 0;
        if (latest_synced_pos) |pos| rs.last_seen_pos = pos;
    } else {
        // When a room previously held only local outbox echoes (`last_seen_pos == null`), treat
        // every subsequent synced remote message as new until the user returns to the end.
        const seen_pos: i64 = rs.last_seen_pos orelse std.math.minInt(i64);
        var new_synced: usize = 0;
        var first_new: ?usize = null;
        for (messages, 0..) |m, idx| {
            if (m.delivery != .synced) continue;
            const pos = m.position orelse continue;
            if (pos <= seen_pos) continue;
            if (current_user) |me| {
                if (std.mem.eql(u8, m.sender, me)) continue;
            }
            if (first_new == null) first_new = idx;
            new_synced += 1;
        }
        unread_boundary_idx = first_new;
        rs.unread_below_count = new_synced;
    }

    if (show_load_older) {
        ui.key(c, "load-older");
        const top_bar = ui.div(c).row().wFull().h(36).itemsCenter().justifyCenter().pb(6);
        if (self.reader.loading_older) {
            ui.text(c, "Loading older messages…", .{ .size = 13, .color = c.theme.muted });
        } else if (design.link(c, "Load older messages")) {
            if (self.reader.loadOlder()) {
                rs.following = false;
                c.scroll_follow.put(c.gpa, scroll_id, false) catch {};
                rs.loading_older_anchor = true;
                rs.older_load_settled = false;
                c.changed = true;
            }
        }
        top_bar.end();
    } else if (show_history_start) {
        // Reserve the same 36pt slot at the top once pagination reaches the beginning of cached history
        // so non-renderable final pages never shift message bodies upward even at scroll offset 0.
        ui.key(c, "load-older");
        const top_bar = ui.div(c).row().wFull().h(36).itemsCenter().justifyCenter().pb(6);
        ui.text(c, "Beginning of cached history", .{ .size = 12, .color = c.theme.muted });
        top_bar.end();
    }

    if (messages.len == 0 and !self.reader.failed) {
        ui.text(c, "No recent messages", .{ .color = c.theme.muted });
    }

    var next_anchor_id: u64 = 0;
    var next_anchor_content_y: f32 = 0;
    var next_anchor_viewport_y: f32 = 0;
    var next_anchor_pos: ?i64 = null;
    for (messages, 0..) |m, idx| {
        var key_buf: [64]u8 = undefined;
        const row_key = messageKey(&key_buf, m, idx);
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
            // Key each date divider by the first message in its run so recurring UTC days
            // (out-of-order origin timestamps) never collide in NanoUI's ID map.
            renderSectionDivider(c, c.print("date:{d}:{s}", .{ day, row_key }), label, false);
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

        ui.key(c, row_key);
        const top_pad: f32 = if (idx == 0 or date_changed or is_unread_boundary) 0 else if (grouped) 4 else 18;
        const item = ui.div(c).column().wFull().pt(top_pad);
        const row = ui.div(c).row().wFull().gap(14);
        var body_id: u64 = 0;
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
            ui.key(c, "body");
            const body_wrap = ui.div(c).wFull();
            body_id = body_wrap.c.node(body_wrap.index).id;
            ui.text(c, m.body, .{ .size = 15, .wrap = true });
            body_wrap.end();
            block.end();
        } else {
            ui.div(c).w(38).h(1).end();
            const block = ui.div(c).column().grow();
            ui.key(c, "body");
            const body_wrap = ui.div(c).wFull();
            body_id = body_wrap.c.node(body_wrap.index).id;
            ui.text(c, m.body, .{ .size = 15, .wrap = true });
            body_wrap.end();
            block.end();
        }
        row.end();
        item.end();

        if (!adjusted and next_anchor_id == 0 and prev_box_rect != null and (!at_end or rs.loading_older_anchor)) {
            if (c.rects.get(body_id)) |br| {
                if (br.y + br.h > prev_box_rect.?.y) {
                    next_anchor_id = body_id;
                    next_anchor_content_y = (br.y - prev_box_rect.?.y) + rect_scroll;
                    // Pair viewport Y with `prev_scroll` (not `rect_scroll`) so a wheel scroll
                    // arriving on the same frame as a height change is preserved by compensation.
                    next_anchor_viewport_y = next_anchor_content_y - prev_scroll;
                    next_anchor_pos = m.position;
                }
            }
        }
    }
    ui.end(c);

    if (at_end and !rs.loading_older_anchor) {
        rs.anchor_body_id = 0;
        rs.anchor_pos = null;
    } else if (!adjusted and !dragging_thumb and !overscrolling and !settling_overscroll and next_anchor_id != 0) {
        rs.anchor_body_id = next_anchor_id;
        rs.anchor_content_y = next_anchor_content_y;
        rs.anchor_viewport_y = next_anchor_viewport_y;
        if (next_anchor_pos) |pos| rs.anchor_pos = pos;
    } else if (rs.anchor_body_id == 0 and prev_max > 0 and !at_end) {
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
            c.scroll_follow.put(c.gpa, scroll_id, true) catch {};
            rs.following = true;
            rs.anchor_body_id = 0;
            rs.anchor_pos = null;
            rs.loading_older_anchor = false;
            rs.older_load_settled = false;
            rs.unread_below_count = 0;
            if (latest_synced_pos) |pos| rs.last_seen_pos = pos;
            c.changed = true;
        }
        jump_bar.end();
    }

    if (allow_load_older) {
        self.reader.setPinnedMinPos(rs.pinnedMinPos());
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
    // Apply deferred room selection between build passes so the previous room's state is never
    // rendered against a freshly cleared reader in the same frame.
    if (self.pending_select) |next_id| {
        self.pending_select = null;
        defer gpa.free(next_id);
        self.select(io, next_id);
    }
    const compact = c.size.w < 700;
    const rooms = if (session == null) &sample_rooms else self.worker.rooms.items;
    const active: ?Inbox.Room = for (rooms) |room| {
        if (std.mem.eql(u8, self.selected orelse "", room.id)) break room;
    } else if (rooms.len > 0) rooms[0] else null;
    if (active) |room| {
        if (!std.mem.eql(u8, self.selected orelse "", room.id)) self.select(io, room.id);
    } else if (self.selected != null) self.select(io, null);
    if (session) |s| if (self.selected) |id| {
        if (self.room_states.getPtr(id)) |rs| {
            var pin = rs.pinnedMinPos();
            if (pin == null and rs.scroll_id != 0 and ui.scrollMax(c, rs.scroll_id) > 0 and !ui.scrollAtEnd(c, rs.scroll_id)) {
                // If the user scrolled away from the bottom on the same frame a sync refresh
                // triggers, pin the oldest currently loaded synced row (or 0 for outbox-only
                // rooms) BEFORE `reader.poll` starts so a 50+ burst cannot evict visible history.
                for (self.reader.messages.items) |m| {
                    if (m.delivery == .synced) {
                        if (m.position) |pos| {
                            pin = if (pin) |cur| @min(cur, pos) else pos;
                        }
                    }
                }
                if (pin == null) pin = rs.last_seen_pos orelse if (rs.has_seen_messages) @as(i64, 0) else null;
            }
            self.reader.setPinnedMinPos(pin);
        }
        self.reader.poll(io, root, s, id, self.worker.offline);
    };

    if (self.worker.hasPendingCommands() or self.pending_select != null) {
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
    // Explicit keys on body and chat keep timeline scroll IDs stable across compact toggles and banners.
    ui.key(c, "ws-body");
    const body = ui.div(c).row().wFull().grow();
    defer body.end();
    if (!compact or !self.show_room or active == null) {
        ui.key(c, "ws-side");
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
        ui.key(c, c.print("room-list:{d}", .{self.session_generation}));
        const list = ui.div(c).column().wFull().grow().scrollY().gap(4);
        self.trackScrollId(list.c.node(list.index).id);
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
                if (!current) self.queueSelect(room.id);
                self.show_room = true;
                c.frameIn(0);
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
    ui.key(c, "ws-chat");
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
    self.viewTimeline(c, room, messages, session != null, if (session) |s| s.user_id else null);
    ui.divider(c);
    ui.key(c, "ws-composer");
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
        ui.key(c, "ws-composer-bar");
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
            self.ws.viewTimeline(c, .{ .id = "!var:test", .title = "Var" }, &self.messages, false, null);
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

test "timeline keeps wheel scroll position across retained frame and next full build" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [30]Inbox.Message = undefined,
        tick: usize = 0,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            ui.text(c, c.print("tick:{d}", .{self.tick}), .{ .size = 12 });
            self.ws.viewTimeline(c, .{ .id = "!wheel:test", .title = "Wheel" }, &self.messages, false, null);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [30][16]u8 = undefined;
    for (0..30) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$w_{d:0>2}", .{i});
        scene.messages[i] = .{
            .sender = if (i % 2 == 0) "@alice:test" else "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 120_000,
            .body = "Scrollable timeline row body",
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!wheel:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;
    const cx = box_rect.x + box_rect.w * 0.5;
    const cy = box_rect.y + box_rect.h * 0.5;

    // First wheel up leaves end and establishes an anchor.
    tester.scroll(cx, cy, 120);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(rs.anchor_body_id != 0);

    // Second wheel up exercises NanoUI's retained scroll path (translating rects without full rebuild).
    const before_wheel = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    tester.scroll(cx, cy, 60);
    const after_wheel = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    try std.testing.expect(after_wheel < before_wheel - 10);

    // Trigger a full rebuild; anchor compensation must NOT undo the user's wheel scroll.
    scene.tick += 1;
    tester.ctx.changed = true;
    tester.settle(0.2);
    const after_rebuild = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    try std.testing.expect(@abs(after_rebuild - after_wheel) <= 1.0);
}

test "timeline keeps anchored message body steady when same-author prepend merges it into a group" {
    const Scene = struct {
        ws: Workspace = .{},
        all: [30]Inbox.Message = undefined,
        start: usize = 10,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, .{ .id = "!grp-pre:test", .title = "Grp" }, self.all[self.start..], false, null);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [30][16]u8 = undefined;
    var body_bufs: [30][32]u8 = undefined;
    for (0..30) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$gp_{d:0>2}", .{i});
        const body = try std.fmt.bufPrint(&body_bufs[i], "Same author msg {d}", .{i});
        scene.all[i] = .{
            .sender = "@alice:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 60_000,
            .body = body,
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 240 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!grp-pre:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, 0);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    // Message 10 currently renders ungrouped (with sender header). Prepending messages 0..9 from
    // @alice:test 1 minute earlier merges message 10 into a grouped continuation row.
    const body_before = tester.findText("Same author msg 10") orelse return error.TextNotFound;
    scene.start = 0;
    tester.ctx.changed = true;
    tester.settle(0.2);
    const body_after = tester.findText("Same author msg 10") orelse return error.TextNotFound;
    try std.testing.expect(@abs(body_after.y - body_before.y) <= 2.0);
}

test "timeline widening clamp preserves anchor and unread boundary instead of jumping to end" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [30]Inbox.Message = undefined,
        count: usize = 26,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, .{ .id = "!clamp:test", .title = "Clamp" }, self.messages[0..self.count], false, "@alice:test");
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [30][16]u8 = undefined;
    var body_bufs: [30][32]u8 = undefined;
    for (0..30) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$cl_{d:0>2}", .{i});
        const body = if (i < 12)
            "Long wrapped paragraph above the viewport that occupies many lines in a narrow window and collapses dramatically when the window widens."
        else if (i == 16)
            "Clamp anchor target"
        else
            try std.fmt.bufPrint(&body_bufs[i], "Tail row {d}", .{i});
        scene.messages[i] = .{
            .sender = "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 600_000,
            .position = @intCast(i + 1),
            .body = body,
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 320, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!clamp:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;
    const target_at_end = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    const cur_scroll = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, @max(0, cur_scroll + (target_at_end.y - (box_rect.y + 40))));
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    // Deliver 2 unread messages while scrolled up.
    scene.count = 28;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("New messages"));
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));
    const anchor_before = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    const scroll_before_widen = ui.scrollOffset(&tester.ctx, scroll_id, .y);

    // Widen enough that wrapped paragraphs above shrink and `new_max < scroll_before_widen`,
    // forcing NanoUI to clamp the old offset before Workspace runs anchor compensation.
    tester.resize(980, 360);
    tester.settle(0.2);
    try std.testing.expect(ui.scrollMax(&tester.ctx, scroll_id) < scroll_before_widen);
    try std.testing.expect(!rs.following);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(tester.hasText("New messages"));
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));
    const anchor_after = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after.y - anchor_before.y) <= 2.0);
}

test "timeline detects incoming synced messages after scrolling up on an outbox-only timeline" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [22]Inbox.Message = undefined,
        count: usize = 20,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, .{ .id = "!outbox-only:test", .title = "OutboxOnly" }, self.messages[0..self.count], false, "@alice:test");
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var txn_bufs: [20][16]u8 = undefined;
    var body_bufs: [20][24]u8 = undefined;
    for (0..20) |i| {
        const txn = try std.fmt.bufPrint(&txn_bufs[i], "txn_{d:0>2}", .{i});
        const body = try std.fmt.bufPrint(&body_bufs[i], "Local echo {d}", .{i});
        scene.messages[i] = .{
            .sender = "@alice:test",
            .time = "",
            .delivery = .queued_offline,
            .transaction_id = txn,
            .body = body,
        };
    }
    scene.messages[20] = .{
        .sender = "@bob:test",
        .time = "10:05",
        .timestamp_ms = 1_700_000_300_000,
        .position = 1,
        .delivery = .synced,
        .event_id = "$first_remote",
        .body = "First remote arrival",
    };

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 240 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!outbox-only:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, 0);
    tester.settle(0.2);
    try std.testing.expect(!rs.following);

    // First remote synced message arrives while scrolled up on an outbox-only timeline.
    scene.count = 21;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("New messages"));
    try std.testing.expect(tester.hasText("Jump to latest (1 new)"));
}

test "anchor compensation preserves concurrent user wheel input during above-viewport height change" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [24]Inbox.Message = undefined,
        expanded: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            self.messages[2].body = if (self.expanded)
                "Expanded multiline block.\nLine 2.\nLine 3.\nLine 4.\nLine 5.\nLine 6.\nLine 7.\nLine 8."
            else
                "Short";
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, .{ .id = "!wheel-grow:test", .title = "WheelGrow" }, &self.messages, false, null);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [24][16]u8 = undefined;
    for (0..24) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$wg_{d:0>2}", .{i});
        scene.messages[i] = .{
            .sender = if (i % 2 == 0) "@alice:test" else "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 120_000,
            .body = if (i == 2) "Short" else if (i == 12) "Wheel grow anchor" else "Row content",
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!wheel-grow:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;
    const anchor_init = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, @max(0, ui.scrollOffset(&tester.ctx, scroll_id, .y) + (anchor_init.y - (box_rect.y + 80))));
    tester.settle(0.2);
    const anchor_before = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;

    // Same-frame test: expand message 2 AND wheel UP by 40 points on the EXACT same frame.
    scene.expanded = true;
    tester.ctx.changed = true;
    tester.scroll(box_rect.x + box_rect.w * 0.5, box_rect.y + box_rect.h * 0.5, 40);
    tester.settle(0.2);

    // Final anchor Y must reflect the user's +40pt downward shift rather than snapping back to `anchor_before.y`.
    const anchor_after = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;
    try std.testing.expect(@abs((anchor_after.y - anchor_before.y) - 40.0) <= 3.0);

    // Next-frame test: collapse message 2 on frame 1, then wheel UP 40pt before compensation on frame 2.
    const anchor_mid = anchor_after;
    scene.expanded = false;
    tester.ctx.changed = true;
    tester.frame();
    tester.scroll(box_rect.x + box_rect.w * 0.5, box_rect.y + box_rect.h * 0.5, 40);
    tester.settle(0.2);
    const anchor_final = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;
    try std.testing.expect(@abs((anchor_final.y - anchor_mid.y) - 40.0) <= 3.0);
}
