//! How far the others read each room (`m.receipt` with `m.read`), as far as this session heard of it.
// ponytail: only in memory. The server repeats receipts in a first sync only, so after a restart one
// shows once its user reads something new. Store them if that is not enough.
const std = @import("std");
const matrix = @import("matrix");
const Inbox = @import("../Inbox.zig");
const Receipts = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Receipt = struct { event_id: []u8, ts: i64 };
pub const Users = std.array_hash_map.String(Receipt);

rooms: std.StringHashMapUnmanaged(Users) = .empty,

pub fn deinit(self: *Receipts) void {
    var iterator = self.rooms.iterator();
    while (iterator.next()) |room| {
        for (room.value_ptr.keys(), room.value_ptr.values()) |user, receipt| {
            gpa.free(user);
            gpa.free(receipt.event_id);
        }
        room.value_ptr.deinit(gpa);
        gpa.free(room.key_ptr.*);
    }
    self.rooms.deinit(gpa);
    self.* = .{};
}

/// By user. Without those of `me`, which `collect` leaves out.
pub fn of(self: *const Receipts, room_id: Text) Users {
    return self.rooms.get(room_id) orelse .empty;
}

/// The receipts of one sync. Takes nothing from `update`.
pub fn collect(update: *const matrix.SyncClient.Update, me: Text) Receipts {
    var self: Receipts = .{};
    const joined = update.response.batch().rooms.join.map;
    for (joined.keys(), joined.values()) |room_id, room| for (room.ephemeral.events) |raw| {
        const doc = matrix.parseJson(gpa, raw.bytes) catch continue;
        defer doc.deinit();
        if (!std.mem.eql(u8, Inbox.string(doc.value, "type") orelse continue, "m.receipt")) continue;
        // A lost receipt is no loss under memory pressure, as the next one takes its place.
        self.add(room_id, Inbox.field(doc.value, "content") orelse continue, me) catch {};
    };
    return self;
}

fn add(self: *Receipts, room_id: Text, content: std.json.Value, me: Text) !void {
    if (content != .object) return;
    for (content.object.keys(), content.object.values()) |event_id, kinds| {
        // A private receipt (`m.read.private`) is of the own user only.
        const users = Inbox.field(kinds, "m.read") orelse continue;
        if (users != .object) continue;
        for (users.object.keys(), users.object.values()) |user, data| {
            if (std.mem.eql(u8, user, me)) continue;
            // One in a thread says nothing about the room.
            if (Inbox.string(data, "thread_id")) |thread| if (!std.mem.eql(u8, thread, "main")) continue;
            const stamp = Inbox.field(data, "ts") orelse std.json.Value{ .number_string = "0" };
            if (stamp != .number_string) continue;
            try self.put(room_id, user, event_id, std.fmt.parseInt(i64, stamp.number_string, 10) catch 0);
        }
    }
}

/// Moves a user forward, never back.
fn put(self: *Receipts, room_id: Text, user: Text, event_id: Text, ts: i64) !void {
    const room = self.rooms.getPtr(room_id) orelse room: {
        const key = try gpa.dupe(u8, room_id);
        errdefer gpa.free(key);
        try self.rooms.put(gpa, key, .empty);
        break :room self.rooms.getPtr(room_id).?;
    };
    const copy = try gpa.dupe(u8, event_id);
    errdefer gpa.free(copy);
    if (room.getPtr(user)) |old| {
        if (ts < old.ts) return gpa.free(copy);
        gpa.free(old.event_id);
        old.* = .{ .event_id = copy, .ts = ts };
        return;
    }
    const name = try gpa.dupe(u8, user);
    errdefer gpa.free(name);
    try room.put(gpa, name, .{ .event_id = copy, .ts = ts });
}

/// Takes over what a sync brought.
pub fn merge(self: *Receipts, news: *const Receipts) void {
    var iterator = news.rooms.iterator();
    while (iterator.next()) |room| for (room.value_ptr.keys(), room.value_ptr.values()) |user, receipt| {
        self.put(room.key_ptr.*, user, receipt.event_id, receipt.ts) catch {};
    };
}

test "a receipt moves its user forward only, and own, private and thread receipts do not count" {
    var receipts: Receipts = .{};
    defer receipts.deinit();
    for ([_][2]Text{
        .{ "{\"$a\":{\"m.read\":{\"@b:x\":{\"ts\":5},\"@me:x\":{\"ts\":5}},\"m.read.private\":{\"@c:x\":{\"ts\":5}}}}", "$a" },
        .{ "{\"$b\":{\"m.read\":{\"@b:x\":{\"ts\":9,\"thread_id\":\"$t\"}}}}", "$a" },
        .{ "{\"$b\":{\"m.read\":{\"@b:x\":{\"ts\":8,\"thread_id\":\"main\"}}}}", "$b" },
        .{ "{\"$a\":{\"m.read\":{\"@b:x\":{\"ts\":7}}},\"$c\":1}", "$b" },
    }) |case| {
        const doc = try matrix.parseJson(std.testing.allocator, case[0]);
        defer doc.deinit();
        var news: Receipts = .{};
        defer news.deinit();
        try news.add("!r:x", doc.value, "@me:x");
        receipts.merge(&news);
        try std.testing.expectEqual(1, receipts.of("!r:x").count());
        try std.testing.expectEqualStrings(case[1], receipts.of("!r:x").get("@b:x").?.event_id);
    }
    try std.testing.expectEqual(0, receipts.of("!other:x").count());
}
