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

query: ui.TextBuffer = .{},
drafts: std.StringHashMapUnmanaged(Draft) = .empty,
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
    self.reader.dirty = next != null;
    self.send_error = false;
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
            design.room(c, initial(room.title), room.title, 0);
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
    {
        _ = c.open(.{ .width = .fill, .grow = 1, .scroll = true, .follow_end = true, .padding = .all(22), .gap = 22 }, room.id);
        defer c.end();
        if (messages.len == 0 and !self.reader.failed) ui.text(c, if (self.reader.job != null) "Loading messages…" else "No recent messages", .{ .color = c.theme.muted });
        for (messages, 0..) |m, idx| {
            if (m.transaction_id) |txn_id| {
                ui.key(c, txn_id);
            } else if (m.event_id) |eid| {
                ui.key(c, eid);
            } else {
                ui.key(c, c.print("msg:{d}", .{idx}));
            }
            const row = ui.div(c).row().wFull().gap(14);
            defer row.end();
            const avatar = ui.div(c).size(38, 38).roundedFull().bg(c.theme.surface_hover).center();
            ui.text(c, initial(m.sender), .{ .weight = .bold });
            avatar.end();
            const block = ui.div(c).column().grow().gap(6);
            defer block.end();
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
        }
    }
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
    .{ .id = "design", .title = "Zatrix design" },
    .{ .id = "dev", .title = "Engineering", .encrypted = true },
    .{ .id = "m", .title = "Morgan" },
    .{ .id = "general", .title = "General" },
    .{ .id = "docs", .title = "Documentation" },
};
const sample_messages = [_]Inbox.Message{
    .{ .sender = "@morgan:example.org", .time = "09:12", .body = "I put the first set of sketches in the design room." },
    .{ .sender = "@alex:example.org", .time = "09:16", .body = "The narrow layout looks good. Can we keep the room search visible when the window gets smaller?" },
    .{ .sender = "@morgan:example.org", .time = "09:18", .body = "Yes. The room list gets its own view on small screens." },
    .{ .sender = "@sam:example.org", .time = "09:31", .body = "I tried the Paper theme this morning. It works well in daylight." },
    .{ .sender = "@alex:example.org", .time = "09:42", .body = "Let’s compare both versions at the next design review." },
};
