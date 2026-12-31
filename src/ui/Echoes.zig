//! What the user did and the server has not confirmed yet, drawn as if it had: sent texts, left
//! rooms, tags, notification modes, read rooms and rooms marked as unread. Each entry goes away once a sync shows the same, or
//! when its request fails.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Inbox = @import("../Inbox.zig");
const Tags = Inbox.RoomActions;
const Markdown = @import("../client/Markdown.zig");
const Echoes = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// A text on its way through the outbox. Its transaction ID identifies it in the timeline.
const Sent = struct {
    request_id: u64,
    transaction_id: [32]u8,
    room: []u8,
    body: []u8,
    /// What the user typed, if it is not the body.
    typed: ?[]u8,
    is_emote: bool,
    literal: bool,
    /// Its HTML, if the user hides a part of the text.
    html: ?[]u8 = null,
    at_ms: u64,
    /// The outbox holds it, so the reader finds it from this read on.
    in_read: ?u64 = null,
};
const Mode = struct { action_id: u64, room: []u8, mode: Inbox.PushRules.Mode };
const Tag = struct {
    action_id: u64,
    room: []u8,
    tag: []u8,
    on: bool,
    order: ?f64,
    /// The server took it. Until then a sync can still show an earlier change.
    is_stored: bool = false,
};
const Mark = struct {
    action_id: u64,
    room: []u8,
    unread: bool,
    /// Syncs so far when the server took it. Until then a sync can still show an earlier change.
    stored_at: ?u64 = null,
};
/// A change of a room in a Space.
const Child = struct {
    action_id: u64,
    room: []u8,
    space: []u8,
    order: ?[]u8 = null,
    suggested: ?bool = null,
    /// As in `Mark`.
    stored_at: ?u64 = null,
};
/// A section that is new or has a new name, or one that is deleted if it has none.
const Section = struct {
    action_id: u64,
    tag: []u8,
    name: ?[]u8,
    /// As in `Mark`.
    stored_at: ?u64 = null,

    fn free(self: Section) void {
        gpa.free(self.tag);
        if (self.name) |name| gpa.free(name);
    }
};
const Leave = struct { action_id: u64, room: []u8 };
const Read = struct {
    room: []u8,
    notifications: u64,
    highlights: u64,
    /// Syncs so far when the server took the read marker. The next one has its own counts.
    stored_at: ?u64 = null,
};

sent: std.ArrayList(Sent) = .empty,
modes: std.ArrayList(Mode) = .empty,
tags: std.ArrayList(Tag) = .empty,
leaves: std.ArrayList(Leave) = .empty,
marks: std.ArrayList(Mark) = .empty,
read: std.ArrayList(Read) = .empty,
children: std.ArrayList(Child) = .empty,
sections: std.ArrayList(Section) = .empty,

pub fn deinit(self: *Echoes) void {
    for (self.sent.items) |s| freeSent(s);
    self.sent.deinit(gpa);
    inline for (.{ &self.modes, &self.tags, &self.leaves, &self.read, &self.marks, &self.children }) |list| {
        for (list.items) |item| free(item);
        list.deinit(gpa);
    }
    for (self.sections.items) |section| section.free();
    self.sections.deinit(gpa);
}

fn free(item: anytype) void {
    gpa.free(item.room);
    if (@TypeOf(item) == Tag) gpa.free(item.tag);
    if (@TypeOf(item) == Child) {
        gpa.free(item.space);
        if (item.order) |order| gpa.free(order);
    }
}

fn freeSent(s: Sent) void {
    gpa.free(s.room);
    wipe(s.body);
    if (s.typed) |typed| wipe(typed);
    if (s.html) |html| wipe(html);
}

fn wipe(text: []u8) void {
    std.crypto.secureZero(u8, text);
    gpa.free(text);
}

fn same(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

pub const Outgoing = struct {
    body: Text,
    style: Inbox.Worker.TextStyle = .{},
    /// What goes back into the draft if it cannot be stored, instead of the body.
    typed: ?Text = null,
};

/// Queues a text and shows it at once. False if it could not be queued.
pub fn send(self: *Echoes, io: std.Io, worker: *Inbox.Worker, room: Text, message: Outgoing) bool {
    self.sent.ensureUnusedCapacity(gpa, 1) catch return false;
    const room_copy = gpa.dupe(u8, room) catch return false;
    const body_copy = gpa.dupe(u8, message.body) catch {
        gpa.free(room_copy);
        return false;
    };
    const typed_copy = if (message.typed) |typed| gpa.dupe(u8, typed) catch {
        gpa.free(room_copy);
        wipe(body_copy);
        return false;
    } else null;
    const html_copy = if (message.style.html) |html| if (Markdown.isLiteral(html)) null else gpa.dupe(u8, html) catch {
        gpa.free(room_copy);
        wipe(body_copy);
        if (typed_copy) |typed| wipe(typed);
        return false;
    } else null;
    const transaction_id = matrix.send.newTransactionId(io);
    const request_id = worker.enqueueTextAs(room, message.body, transaction_id, message.style) orelse {
        gpa.free(room_copy);
        wipe(body_copy);
        if (typed_copy) |typed| wipe(typed);
        if (html_copy) |html| wipe(html);
        return false;
    };
    self.sent.appendAssumeCapacity(.{
        .request_id = request_id,
        .transaction_id = transaction_id,
        .room = room_copy,
        .body = body_copy,
        .typed = typed_copy,
        .is_emote = message.style.msgtype == .emote,
        .literal = if (message.style.html) |html| Markdown.isLiteral(html) else false,
        .html = html_copy,
        .at_ms = nowMs(io),
    });
    return true;
}

pub fn nowMs(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
}

/// The outbox took the text. `shown_room` is read again as read number `next_read`.
pub fn stored(self: *Echoes, request_id: u64, shown_room: ?Text, next_read: u64) void {
    for (self.sent.items, 0..) |*s, index| {
        if (s.request_id != request_id) continue;
        // Another room is read when it opens.
        if (!same(s.room, shown_room orelse "")) freeSent(self.sent.orderedRemove(index)) else s.in_read = next_read;
        return;
    }
}

pub const Refused = struct { room: []u8, body: []u8, transaction_id: [32]u8 };

/// Takes back the text of a failed request, or the newest if `request_id` is null. The caller frees it.
pub fn refused(self: *Echoes, request_id: ?u64) ?Refused {
    var index = self.sent.items.len;
    while (index > 0) {
        index -= 1;
        const s = self.sent.items[index];
        if (request_id) |id| if (s.request_id != id) continue;
        if (s.in_read != null) continue;
        _ = self.sent.orderedRemove(index);
        if (s.html) |html| wipe(html);
        const typed = s.typed orelse return .{ .room = s.room, .body = s.body, .transaction_id = s.transaction_id };
        wipe(s.body);
        return .{ .room = s.room, .body = typed, .transaction_id = s.transaction_id };
    }
    return null;
}

/// The reader starts over with another room, whose first read finds what the outbox holds.
pub fn roomChanged(self: *Echoes) void {
    var index: usize = 0;
    while (index < self.sent.items.len) {
        if (self.sent.items[index].in_read != null) freeSent(self.sent.orderedRemove(index)) else index += 1;
    }
}

/// `messages` of `room` with the texts that they do not hold yet.
pub fn messages(self: *Echoes, a: std.mem.Allocator, room: Text, me: Text, offline: bool, raw: []const Inbox.Message, reads: u64) []const Inbox.Message {
    if (self.sent.items.len == 0) return raw;
    var list: std.ArrayList(Inbox.Message) = .empty;
    list.appendSlice(a, raw) catch return raw;
    var index: usize = 0;
    next: while (index < self.sent.items.len) {
        const s = &self.sent.items[index];
        if (!same(s.room, room)) {
            index += 1;
            continue;
        }
        for (list.items[0..raw.len]) |*m| {
            if (!same(m.transaction_id orelse continue, &s.transaction_id)) continue;
            if (m.delivery == .pending or m.delivery == .sent) {
                // The outbox has no time, which would move the row until the sync.
                m.timestamp_ms = s.at_ms;
                m.time = clock(a, s.at_ms);
                index += 1;
            } else freeSent(self.sent.orderedRemove(index));
            continue :next;
        }
        if (s.in_read != null and reads >= s.in_read.?) {
            freeSent(self.sent.orderedRemove(index));
            continue;
        }
        var echo: Inbox.Message = .{
            .sender = me,
            .body = a.dupe(u8, s.body) catch return raw,
            .time = clock(a, s.at_ms),
            .timestamp_ms = s.at_ms,
            .delivery = if (offline) .queued_offline else .pending,
            .transaction_id = a.dupe(u8, &s.transaction_id) catch return raw,
            .msgtype = if (s.is_emote) "m.emote" else null,
        };
        if (s.html) |html| echo.setHtml(a, html) catch return raw;
        echo.literal = s.literal;
        list.append(a, echo) catch return raw;
        index += 1;
    }
    return list.items;
}

pub fn clock(a: std.mem.Allocator, ms: u64) Text {
    const minutes = ms / 60_000;
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ minutes / 60 % 24, minutes % 60 }) catch "";
}

/// Hides a room whose leave request is on its way.
pub fn leave(self: *Echoes, room: Text, action_id: u64) void {
    const copy = gpa.dupe(u8, room) catch return;
    self.leaves.append(gpa, .{ .action_id = action_id, .room = copy }) catch gpa.free(copy);
}

pub fn setMode(self: *Echoes, room: Text, mode: Inbox.PushRules.Mode, action_id: u64) void {
    drop(Mode, &self.modes, room);
    const copy = gpa.dupe(u8, room) catch return;
    self.modes.append(gpa, .{ .action_id = action_id, .room = copy, .mode = mode }) catch gpa.free(copy);
}

pub fn setMarked(self: *Echoes, room: Text, unread: bool, action_id: u64) void {
    drop(Mark, &self.marks, room);
    const copy = gpa.dupe(u8, room) catch return;
    self.marks.append(gpa, .{ .action_id = action_id, .room = copy, .unread = unread }) catch gpa.free(copy);
}

/// The server took the mark after `syncs` syncs.
pub fn markStored(self: *Echoes, action_id: u64, syncs: u64) void {
    for (self.marks.items) |*m| if (m.action_id == action_id) {
        m.stored_at = syncs;
    };
}

/// Whether the room shows as marked by the user.
pub fn isMarked(self: *const Echoes, room: Inbox.Room) bool {
    for (self.marks.items) |m| if (same(m.room, room.id)) return m.unread;
    return room.marked_unread;
}

pub fn setTag(self: *Echoes, change: Inbox.Action.SetTag, action_id: u64) void {
    self.dropTag(change.room_id, change.tag);
    const room = gpa.dupe(u8, change.room_id) catch return;
    const tag = gpa.dupe(u8, change.tag) catch return gpa.free(room);
    self.tags.append(gpa, .{ .action_id = action_id, .room = room, .tag = tag, .on = change.on, .order = change.order }) catch {
        gpa.free(room);
        gpa.free(tag);
    };
}

pub fn tagStored(self: *Echoes, action_id: u64) void {
    for (self.tags.items) |*t| if (t.action_id == action_id) {
        t.is_stored = true;
    };
}

fn dropTag(self: *Echoes, room: Text, tag: Text) void {
    for (self.tags.items, 0..) |t, index| if (same(t.room, room) and same(t.tag, tag)) {
        free(self.tags.orderedRemove(index));
        return;
    };
}

/// Forgets the tags of rooms that were left, so that they do not come back with the room.
pub fn forgetGone(self: *Echoes, joined: []const Inbox.Room, joined_spaces: []const Inbox.Space) void {
    var index = self.tags.items.len;
    next: while (index > 0) {
        index -= 1;
        const room = self.tags.items[index].room;
        for (joined) |r| if (same(r.id, room)) continue :next;
        for (joined_spaces) |s| if (same(s.id, room)) continue :next;
        free(self.tags.orderedRemove(index));
    }
}

/// `room` with the tags that are on their way. Forgets those that the sync already shows.
fn tagged(self: *Echoes, a: std.mem.Allocator, room: Inbox.Room) error{OutOfMemory}!Inbox.Room {
    var shown = room;
    var index: usize = 0;
    while (index < self.tags.items.len) {
        const t = self.tags.items[index];
        if (!same(t.room, room.id)) {
            index += 1;
            continue;
        }
        const is_there = if (same(t.tag, Tags.favourite_tag))
            room.favourite and (t.order == null or std.math.approxEqAbs(f64, t.order.?, room.favourite_order orelse 2, 1e-9))
        else if (same(t.tag, Tags.low_priority_tag))
            room.low_priority
        else
            has(room.tags, t.tag);
        // A favourite whose place is not there yet is one already, so `is_there` does not tell.
        const is_gone = if (same(t.tag, Tags.favourite_tag)) !room.favourite else !is_there;
        if (t.is_stored and if (t.on) is_there else is_gone) {
            free(self.tags.orderedRemove(index));
            continue;
        }
        index += 1;
        if (same(t.tag, Tags.favourite_tag)) {
            shown.favourite = t.on;
            shown.favourite_order = if (t.on) t.order else null;
        } else if (same(t.tag, Tags.low_priority_tag)) {
            shown.low_priority = t.on;
        } else {
            var list: std.ArrayList(Text) = .empty;
            for (shown.tags) |tag| if (!same(tag, t.tag)) try list.append(a, tag);
            if (t.on) try list.append(a, try a.dupe(u8, t.tag));
            std.mem.sort(Text, list.items, {}, Tags.lessThan);
            shown.tags = list.items;
        }
    }
    return shown;
}

fn has(list: []const Text, wanted: Text) bool {
    for (list) |item| if (same(item, wanted)) return true;
    return false;
}

pub fn setSection(self: *Echoes, change: Inbox.ElementSections.Change, action_id: u64) error{OutOfMemory}!void {
    const wanted: Inbox.ElementSections.Section, const has_name = switch (change) {
        .create, .rename => |section| .{ section, true },
        .delete => |tag| .{ .{ .tag = tag, .name = "" }, false },
    };
    const tag = try gpa.dupe(u8, wanted.tag);
    errdefer gpa.free(tag);
    const name = if (has_name) try gpa.dupe(u8, wanted.name) else null;
    errdefer if (name) |copy| gpa.free(copy);
    try self.sections.append(gpa, .{ .action_id = action_id, .tag = tag, .name = name });
}

/// The server took the change after `syncs` syncs.
pub fn sectionStored(self: *Echoes, action_id: u64, syncs: u64) void {
    for (self.sections.items) |*section| if (section.action_id == action_id) {
        section.stored_at = syncs;
    };
}

/// The synced sections of Element with what is on its way. Forgets what the sync already shows.
pub fn ownSections(self: *Echoes, a: std.mem.Allocator, raw: []const Inbox.ElementSections.Section, syncs: u64) []const Inbox.ElementSections.Section {
    if (self.sections.items.len == 0) return raw;
    return self.ownSectionsAlloc(a, raw, syncs) catch raw;
}

fn ownSectionsAlloc(self: *Echoes, a: std.mem.Allocator, raw: []const Inbox.ElementSections.Section, syncs: u64) error{OutOfMemory}![]const Inbox.ElementSections.Section {
    const indexOf = Inbox.ElementSections.indexOf;
    var list: std.ArrayList(Inbox.ElementSections.Section) = .empty;
    try list.appendSlice(a, raw);
    var index: usize = 0;
    while (index < self.sections.items.len) {
        const change = self.sections.items[index];
        const synced = indexOf(raw, change.tag);
        const is_there = if (change.name) |name| synced != null and same(raw[synced.?].name, name) else synced == null;
        if (if (change.stored_at) |at| is_there or syncs >= at + 2 else false) {
            self.sections.orderedRemove(index).free();
            continue;
        }
        index += 1;
        const at = indexOf(list.items, change.tag);
        if (change.name) |name| {
            const shown: Inbox.ElementSections.Section = .{ .tag = try a.dupe(u8, change.tag), .name = try a.dupe(u8, name) };
            if (at) |i| list.items[i] = shown else try list.append(a, shown);
        } else if (at) |i| _ = list.orderedRemove(i);
    }
    return list.items;
}

pub fn setChildren(self: *Echoes, update: Inbox.SpaceChildren.Update, action_id: u64) void {
    for (update.changes) |change| self.setChild(update.space_id, change, action_id) catch return;
}

fn setChild(self: *Echoes, space: Text, change: Inbox.SpaceChildren.Change, action_id: u64) error{OutOfMemory}!void {
    const room = try gpa.dupe(u8, change.room_id);
    errdefer gpa.free(room);
    const parent = try gpa.dupe(u8, space);
    errdefer gpa.free(parent);
    const order = if (change.order) |order| try gpa.dupe(u8, order) else null;
    errdefer if (order) |copy| gpa.free(copy);
    try self.children.append(gpa, .{ .action_id = action_id, .room = room, .space = parent, .order = order, .suggested = change.suggested });
}

/// The server took the change after `syncs` syncs.
pub fn childrenStored(self: *Echoes, action_id: u64, syncs: u64) void {
    for (self.children.items) |*child| if (child.action_id == action_id) {
        child.stored_at = syncs;
    };
}

/// The rooms of a Space with the changes that are on their way. Forgets those that the sync shows.
fn placed(self: *Echoes, a: std.mem.Allocator, space: Inbox.Space, syncs: u64) error{OutOfMemory}![]const Inbox.SpaceChild {
    const list = try a.dupe(Inbox.SpaceChild, space.children);
    var index: usize = 0;
    while (index < self.children.items.len) {
        const change = self.children.items[index];
        if (!same(change.space, space.id)) {
            index += 1;
            continue;
        }
        const synced = space.child(change.room);
        const is_there = if (synced) |child|
            (change.order == null or same(change.order.?, child.order orelse "")) and (change.suggested == null or change.suggested.? == child.suggested)
        else
            true;
        // Another moderator can have changed it since.
        if (if (change.stored_at) |at| is_there or syncs >= at + 2 else false) {
            free(self.children.orderedRemove(index));
            continue;
        }
        index += 1;
        for (list) |*child| if (same(child.id, change.room)) {
            if (change.order) |order| child.order = try a.dupe(u8, order);
            if (change.suggested) |suggested| child.suggested = suggested;
        };
    }
    return list;
}

/// The synced Spaces with what is on its way.
pub fn spaces(self: *Echoes, a: std.mem.Allocator, raw: []const Inbox.Space, syncs: u64) []const Inbox.Space {
    if (self.tags.items.len + self.children.items.len == 0) return raw;
    var list: std.ArrayList(Inbox.Space) = .empty;
    for (raw) |space| {
        const room = self.tagged(a, .{ .id = space.id, .title = space.title, .favourite = space.favourite, .favourite_order = space.favourite_order }) catch return raw;
        var shown = space;
        shown.favourite = room.favourite;
        shown.favourite_order = room.favourite_order;
        shown.children = self.placed(a, space, syncs) catch return raw;
        list.append(a, shown) catch return raw;
    }
    std.mem.sort(Inbox.Space, list.items, {}, Inbox.Space.isBefore);
    return list.items;
}

/// The user has the end of the room in view, so its counts are read. True if that is new.
pub fn markRead(self: *Echoes, room: Inbox.Room) bool {
    if (room.notification_count == 0 and room.highlight_count == 0) return false;
    for (self.read.items) |*r| if (same(r.room, room.id)) {
        if (r.notifications == room.notification_count and r.highlights == room.highlight_count) return false;
        r.* = .{ .room = r.room, .notifications = room.notification_count, .highlights = room.highlight_count };
        return true;
    };
    const copy = gpa.dupe(u8, room.id) catch return false;
    self.read.append(gpa, .{ .room = copy, .notifications = room.notification_count, .highlights = room.highlight_count }) catch {
        gpa.free(copy);
        return false;
    };
    return true;
}

/// The server took the read marker of a room after `syncs` syncs.
pub fn readStored(self: *Echoes, room: Text, syncs: u64) void {
    for (self.read.items) |*r| if (same(r.room, room)) {
        r.stored_at = syncs;
    };
}

/// The server refused the read marker of a room.
pub fn readFailed(self: *Echoes, room: Text) void {
    drop(Read, &self.read, room);
}

fn drop(comptime T: type, list: *std.ArrayList(T), room: Text) void {
    for (list.items, 0..) |item, index| if (same(item.room, room)) {
        gpa.free(item.room);
        _ = list.orderedRemove(index);
        return;
    };
}

/// A room request failed, so what it changed is shown as it was.
pub fn failed(self: *Echoes, action_id: u64) void {
    self.sectionFailed(action_id);
    inline for (.{ &self.modes, &self.tags, &self.leaves, &self.marks }) |list| {
        for (list.items, 0..) |item, index| if (item.action_id == action_id) {
            free(item);
            _ = list.orderedRemove(index);
            break;
        };
    }
    var index = self.children.items.len;
    while (index > 0) {
        index -= 1;
        if (self.children.items[index].action_id == action_id) free(self.children.orderedRemove(index));
    }
}

/// A section could not be changed. Without a new one, no room can be in it.
fn sectionFailed(self: *Echoes, action_id: u64) void {
    for (self.sections.items, 0..) |section, index| if (section.action_id == action_id) {
        var i = self.tags.items.len;
        while (i > 0) {
            i -= 1;
            if (same(self.tags.items[i].tag, section.tag)) free(self.tags.orderedRemove(i));
        }
        self.sections.orderedRemove(index).free();
        return;
    };
}

/// The synced `raw` rooms with what is on its way. Forgets what the sync already shows.
pub fn rooms(self: *Echoes, a: std.mem.Allocator, raw: []const Inbox.Room, syncs: u64) []const Inbox.Room {
    if (self.modes.items.len + self.tags.items.len + self.leaves.items.len + self.read.items.len + self.marks.items.len == 0) return raw;
    var index: usize = 0;
    while (index < self.leaves.items.len) {
        const joined = for (raw) |room| {
            if (same(room.id, self.leaves.items[index].room)) break true;
        } else false;
        if (joined) index += 1 else drop(Leave, &self.leaves, self.leaves.items[index].room);
    }
    var list: std.ArrayList(Inbox.Room) = .empty;
    next: for (raw) |room| {
        for (self.leaves.items) |l| if (same(l.room, room.id)) continue :next;
        var shown = self.tagged(a, room) catch return raw;
        for (self.modes.items) |m| if (same(m.room, room.id)) {
            if (room.notify_mode != null and room.notify_mode.? == m.mode) drop(Mode, &self.modes, room.id) else shown.notify_mode = m.mode;
            break;
        };
        for (self.marks.items) |m| if (same(m.room, room.id)) {
            // A later change from another device may be all that the syncs ever show.
            const is_over = if (m.stored_at) |at| room.marked_unread == m.unread or syncs >= at + 2 else false;
            if (is_over) drop(Mark, &self.marks, room.id) else shown.marked_unread = m.unread;
            break;
        };
        for (self.read.items) |r| if (same(r.room, room.id)) {
            // The server counts from zero again once it knows that the room was read.
            if (syncs > r.stored_at orelse syncs or room.notification_count < r.notifications or room.highlight_count < r.highlights) {
                drop(Read, &self.read, room.id);
            } else {
                shown.notification_count -= r.notifications;
                shown.highlight_count -= r.highlights;
            }
            break;
        };
        list.append(a, shown) catch return raw;
    }
    return list.items;
}

test "read counts stay hidden until the server starts over, and new ones show" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var self: Echoes = .{};
    defer self.deinit();
    var room: Inbox.Room = .{ .id = "!a", .title = "A", .notification_count = 5, .highlight_count = 1 };
    try std.testing.expect(self.markRead(room));
    try std.testing.expect(!self.markRead(room));
    try std.testing.expectEqual(0, self.rooms(a, &.{room}, 0)[0].notification_count);
    room.notification_count = 7;
    try std.testing.expectEqual(2, self.rooms(a, &.{room}, 0)[0].notification_count);
    room.notification_count = 1;
    room.highlight_count = 0;
    try std.testing.expectEqual(1, self.rooms(a, &.{room}, 0)[0].notification_count);
    try std.testing.expectEqual(0, self.read.items.len);

    // As many new messages as were read, in the sync after the server took the marker.
    _ = self.markRead(room);
    self.readStored("!a", 4);
    try std.testing.expectEqual(0, self.rooms(a, &.{room}, 4)[0].notification_count);
    try std.testing.expectEqual(1, self.rooms(a, &.{room}, 5)[0].notification_count);
}

test "a left room and a changed mode come back when their request fails" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var self: Echoes = .{};
    defer self.deinit();
    const raw = [_]Inbox.Room{.{ .id = "!a", .title = "A", .notify_mode = .all }};
    self.setMode("!a", .mute, 1);
    try std.testing.expectEqual(.mute, self.rooms(a, &raw, 0)[0].notify_mode.?);
    self.leave("!a", 2);
    try std.testing.expectEqual(0, self.rooms(a, &raw, 0).len);
    self.failed(1);
    self.failed(2);
    try std.testing.expectEqual(.all, self.rooms(a, &raw, 0)[0].notify_mode.?);
    // Once the room is gone from the sync, joining it again shows it.
    self.leave("!a", 3);
    _ = self.rooms(a, &.{}, 0);
    try std.testing.expectEqual(1, self.rooms(a, &raw, 0).len);
}

test "a tag waits for its own request, and goes with its room" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var self: Echoes = .{};
    defer self.deinit();
    var raw = [_]Inbox.Room{.{ .id = "!a", .title = "A" }};
    self.setTag(.{ .room_id = "!a", .tag = Tags.favourite_tag, .on = true }, 1);
    self.setTag(.{ .room_id = "!a", .tag = Tags.favourite_tag, .on = false }, 2);
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);
    // The sync of the first change comes before the server took the second.
    raw[0].favourite = true;
    self.tagStored(1);
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);
    self.tagStored(2);
    raw[0].favourite = false;
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);
    try std.testing.expectEqual(0, self.tags.items.len);

    self.setTag(.{ .room_id = "!a", .tag = Tags.favourite_tag, .on = true }, 3);
    self.forgetGone(&raw, &.{});
    try std.testing.expect(self.rooms(a, &raw, 0)[0].favourite);
    self.forgetGone(&.{}, &.{});
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);

    // One room can have more than one on their way, and a favourite waits for its place too.
    self.setTag(.{ .room_id = "!a", .tag = "u.work", .on = true }, 4);
    self.setTag(.{ .room_id = "!a", .tag = Tags.low_priority_tag, .on = true }, 5);
    self.setTag(.{ .room_id = "!a", .tag = Tags.favourite_tag, .on = true, .order = 0.25 }, 6);
    raw[0].tags = &.{"u.home"};
    raw[0].favourite = true;
    self.tagStored(6);
    const shown = self.rooms(a, &raw, 0)[0];
    try std.testing.expect(shown.low_priority and shown.tags.len == 2 and shown.favourite_order.? == 0.25);
    try std.testing.expectEqualStrings("u.work", shown.tags[1]);
    self.failed(4);
    try std.testing.expectEqual(1, self.rooms(a, &raw, 0)[0].tags.len);
    raw[0].favourite_order = 0.25;
    _ = self.rooms(a, &raw, 0);
    try std.testing.expectEqual(1, self.tags.items.len);
}

test "a mark shows at once, waits for its own request, and gives way to another device" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var self: Echoes = .{};
    defer self.deinit();
    var raw = [_]Inbox.Room{.{ .id = "!a", .title = "A" }};
    self.setMarked("!a", true, 1);
    try std.testing.expect(self.rooms(a, &raw, 0)[0].marked_unread and self.isMarked(raw[0]));
    self.failed(1);
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].marked_unread);

    // The sync of the first change comes before the server took the second.
    self.setMarked("!a", true, 2);
    self.setMarked("!a", false, 3);
    raw[0].marked_unread = true;
    self.markStored(2, 4);
    try std.testing.expect(!self.rooms(a, &raw, 9)[0].marked_unread);
    self.markStored(3, 9);
    try std.testing.expect(!self.rooms(a, &raw, 10)[0].marked_unread);
    // Marked elsewhere right after, so no sync shows it as read.
    try std.testing.expect(self.rooms(a, &raw, 11)[0].marked_unread);
    try std.testing.expectEqual(0, self.marks.items.len);
}
