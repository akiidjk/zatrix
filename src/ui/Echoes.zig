//! What the user did and the server has not confirmed yet, drawn as if it had: sent texts, left
//! rooms, notification modes and read rooms. Each entry goes away once a sync shows the same, or
//! when its request fails.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Inbox = @import("../Inbox.zig");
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
    at_ms: u64,
    /// The outbox holds it, so the reader finds it from this read on.
    in_read: ?u64 = null,
};
const Mode = struct { action_id: u64, room: []u8, mode: Inbox.PushRules.Mode };
const Favourite = struct {
    action_id: u64,
    room: []u8,
    on: bool,
    /// The server took it. Until then a sync can still show an earlier change.
    is_stored: bool = false,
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
favourites: std.ArrayList(Favourite) = .empty,
leaves: std.ArrayList(Leave) = .empty,
read: std.ArrayList(Read) = .empty,

pub fn deinit(self: *Echoes) void {
    for (self.sent.items) |s| freeSent(s);
    self.sent.deinit(gpa);
    inline for (.{ &self.modes, &self.favourites, &self.leaves, &self.read }) |list| {
        for (list.items) |item| gpa.free(item.room);
        list.deinit(gpa);
    }
}

fn freeSent(s: Sent) void {
    gpa.free(s.room);
    wipe(s.body);
    if (s.typed) |typed| wipe(typed);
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
    const transaction_id = matrix.send.newTransactionId(io);
    const request_id = worker.enqueueTextAs(room, message.body, transaction_id, message.style) orelse {
        gpa.free(room_copy);
        wipe(body_copy);
        if (typed_copy) |typed| wipe(typed);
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

pub const Refused = struct { room: []u8, body: []u8 };

/// Takes back the text of a failed request, or the newest if `request_id` is null. The caller frees it.
pub fn refused(self: *Echoes, request_id: ?u64) ?Refused {
    var index = self.sent.items.len;
    while (index > 0) {
        index -= 1;
        const s = self.sent.items[index];
        if (request_id) |id| if (s.request_id != id) continue;
        if (s.in_read != null) continue;
        _ = self.sent.orderedRemove(index);
        const typed = s.typed orelse return .{ .room = s.room, .body = s.body };
        wipe(s.body);
        return .{ .room = s.room, .body = typed };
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
        list.append(a, .{
            .sender = me,
            .body = a.dupe(u8, s.body) catch return raw,
            .time = clock(a, s.at_ms),
            .timestamp_ms = s.at_ms,
            .delivery = if (offline) .queued_offline else .pending,
            .transaction_id = a.dupe(u8, &s.transaction_id) catch return raw,
            .msgtype = if (s.is_emote) "m.emote" else null,
            .literal = s.literal,
        }) catch return raw;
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

pub fn setFavourite(self: *Echoes, room: Text, on: bool, action_id: u64) void {
    drop(Favourite, &self.favourites, room);
    const copy = gpa.dupe(u8, room) catch return;
    self.favourites.append(gpa, .{ .action_id = action_id, .room = copy, .on = on }) catch gpa.free(copy);
}

pub fn favouriteStored(self: *Echoes, action_id: u64) void {
    for (self.favourites.items) |*f| if (f.action_id == action_id) {
        f.is_stored = true;
    };
}

/// Forgets the favourites that were left, so that they do not come back with the room.
pub fn forgetGone(self: *Echoes, joined: []const Inbox.Room, joined_spaces: []const Inbox.Space) void {
    var index = self.favourites.items.len;
    next: while (index > 0) {
        index -= 1;
        const room = self.favourites.items[index].room;
        for (joined) |r| if (same(r.id, room)) continue :next;
        for (joined_spaces) |s| if (same(s.id, room)) continue :next;
        drop(Favourite, &self.favourites, room);
    }
}

fn isFavourite(self: *Echoes, room: Text, synced: bool) bool {
    for (self.favourites.items) |f| if (same(f.room, room)) {
        if (f.is_stored and f.on == synced) drop(Favourite, &self.favourites, room);
        return f.on;
    };
    return synced;
}

/// The synced Spaces with what is on its way.
pub fn spaces(self: *Echoes, a: std.mem.Allocator, raw: []const Inbox.Space) []const Inbox.Space {
    if (self.favourites.items.len == 0) return raw;
    var list: std.ArrayList(Inbox.Space) = .empty;
    for (raw) |space| {
        var shown = space;
        shown.favourite = self.isFavourite(space.id, space.favourite);
        list.append(a, shown) catch return raw;
    }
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

fn drop(comptime T: type, list: *std.ArrayList(T), room: Text) void {
    for (list.items, 0..) |item, index| if (same(item.room, room)) {
        gpa.free(item.room);
        _ = list.orderedRemove(index);
        return;
    };
}

/// A room request failed, so what it changed is shown as it was.
pub fn failed(self: *Echoes, action_id: u64) void {
    inline for (.{ &self.modes, &self.favourites, &self.leaves }) |list| {
        for (list.items, 0..) |item, index| if (item.action_id == action_id) {
            gpa.free(item.room);
            _ = list.orderedRemove(index);
            break;
        };
    }
}

/// The synced `raw` rooms with what is on its way. Forgets what the sync already shows.
pub fn rooms(self: *Echoes, a: std.mem.Allocator, raw: []const Inbox.Room, syncs: u64) []const Inbox.Room {
    if (self.modes.items.len + self.favourites.items.len + self.leaves.items.len + self.read.items.len == 0) return raw;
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
        var shown = room;
        shown.favourite = self.isFavourite(room.id, room.favourite);
        for (self.modes.items) |m| if (same(m.room, room.id)) {
            if (room.notify_mode != null and room.notify_mode.? == m.mode) drop(Mode, &self.modes, room.id) else shown.notify_mode = m.mode;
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

test "a favourite waits for its own request, and goes with its room" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var self: Echoes = .{};
    defer self.deinit();
    var raw = [_]Inbox.Room{.{ .id = "!a", .title = "A" }};
    self.setFavourite("!a", true, 1);
    self.setFavourite("!a", false, 2);
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);
    // The sync of the first change comes before the server took the second.
    raw[0].favourite = true;
    self.favouriteStored(1);
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);
    self.favouriteStored(2);
    raw[0].favourite = false;
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);
    try std.testing.expectEqual(0, self.favourites.items.len);

    self.setFavourite("!a", true, 3);
    self.forgetGone(&raw, &.{});
    try std.testing.expect(self.rooms(a, &raw, 0)[0].favourite);
    self.forgetGone(&.{}, &.{});
    try std.testing.expect(!self.rooms(a, &raw, 0)[0].favourite);
}
