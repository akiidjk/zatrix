//! Who is online (`m.presence`), as far as this session heard of it, and the requests about it.
//! Only in memory: it is old by the next start.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const Inbox = @import("../Inbox.zig");
const Presence = @This();
const Text = []const u8;
const gpa = @import("../session.zig").zeroing_gpa;

pub const State = matrix.presence.Presence;

/// The own message has at most this many characters. Those of others are cut in bytes.
pub const max_message = 100;
const max_message_bytes = 512;

pub const Entry = struct {
    presence: State,
    /// Written by the user, so it is unproven text. Never empty.
    status_msg: ?[]u8 = null,
    /// Milliseconds, as of `updated_at_ms`.
    last_active_ago: ?u64 = null,
    currently_active: ?bool = null,
    updated_at_ms: i64 = 0,

    fn deinit(self: Entry) void {
        if (self.status_msg) |message| gpa.free(message);
    }
};

pub const Set = struct {
    presence: State,
    /// Empty for none. Null leaves it to the server what becomes of the old one.
    status_msg: ?Text = null,
};

users: std.array_hash_map.String(Entry) = .empty,
/// The oldest entry makes room for a new one.
max_users: usize = 4096,

pub fn deinit(self: *Presence) void {
    for (self.users.keys(), self.users.values()) |user, entry| {
        gpa.free(user);
        entry.deinit();
    }
    self.users.deinit(gpa);
    self.* = .{};
}

/// Copies what it keeps.
pub fn put(self: *Presence, user_id: Text, status: matrix.presence.Status, now_ms: i64) error{OutOfMemory}!void {
    const message = cut(status.status_msg orelse "");
    const entry: Entry = .{
        .presence = status.presence,
        .status_msg = if (message.len > 0) try gpa.dupe(u8, message) else null,
        .last_active_ago = status.last_active_ago,
        .currently_active = status.currently_active,
        .updated_at_ms = now_ms,
    };
    errdefer entry.deinit();
    if (self.users.getPtr(user_id)) |old| {
        old.deinit();
        old.* = entry;
        return;
    }
    const key = try gpa.dupe(u8, user_id);
    errdefer gpa.free(key);
    try self.users.ensureUnusedCapacity(gpa, 1);
    // ponytail: linear, so a full table costs a scan for each new user. A list by age if that shows.
    if (self.users.count() >= self.max_users) {
        var oldest: usize = 0;
        for (self.users.values(), 0..) |other, index| {
            if (other.updated_at_ms < self.users.values()[oldest].updated_at_ms) oldest = index;
        }
        const gone = self.users.keys()[oldest];
        self.users.values()[oldest].deinit();
        self.users.swapRemoveAt(oldest);
        gpa.free(gone);
    }
    self.users.putAssumeCapacity(key, entry);
}

fn cut(message: Text) Text {
    if (message.len <= max_message_bytes) return message;
    var end: usize = max_message_bytes;
    while (end > 0 and message[end] & 0xc0 == 0x80) end -= 1;
    return message[0..end];
}

/// What one sync says. Takes nothing from `update`.
pub fn collect(update: *const matrix.SyncClient.Update, now_ms: i64) Presence {
    var self: Presence = .{};
    for (update.response.batch().presence.events) |raw| {
        const doc = matrix.parseJson(gpa, raw.bytes) catch continue;
        defer doc.deinit();
        // Lost under memory pressure, it is only out of date.
        self.add(doc.value, now_ms) catch {};
    }
    return self;
}

fn add(self: *Presence, event: std.json.Value, now_ms: i64) !void {
    if (!std.mem.eql(u8, Inbox.string(event, "type") orelse return, "m.presence")) return;
    const sender = Inbox.string(event, "sender") orelse return;
    _ = matrix.UserId.parseHistorical(sender) catch return;
    const content = Inbox.field(event, "content") orelse return;
    const ago = Inbox.field(content, "last_active_ago") orelse std.json.Value.null;
    const active = Inbox.field(content, "currently_active") orelse std.json.Value.null;
    try self.put(sender, .{
        .presence = std.meta.stringToEnum(State, Inbox.string(content, "presence") orelse return) orelse return,
        .status_msg = if (Inbox.string(content, "status_msg")) |message| @constCast(message) else null,
        .last_active_ago = if (ago == .number_string) std.fmt.parseUnsigned(u64, ago.number_string, 10) catch null else null,
        .currently_active = if (active == .bool) active.bool else null,
    }, now_ms);
}

/// Takes over what a sync brought.
pub fn merge(self: *Presence, news: *const Presence) void {
    for (news.users.keys(), news.users.values()) |user, entry| self.put(user, .{
        .presence = entry.presence,
        .status_msg = entry.status_msg,
        .last_active_ago = entry.last_active_ago,
        .currently_active = entry.currently_active,
    }, entry.updated_at_ms) catch {};
}

/// Runs a request about presence, or returns null if `request` is another kind.
pub fn run(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, request: Action.Request) !?Action.Outcome {
    switch (request) {
        .get_presence => |r| return switch (try matrix.presence.get(http, a, session, r.user_id, .{})) {
            .status => |status| .{ .presence = status },
            .failed => |reason| .{ .failed = .from(reason, io) },
        },
        .set_presence => |r| return switch (try matrix.presence.set(http, a, session, .{ .presence = r.presence, .status_msg = r.status_msg }, .{})) {
            .done => .done,
            .failed => |reason| .{ .failed = .from(reason, io) },
        },
        else => return null,
    }
}

test "presence keeps the latest of each user, drops the oldest user and skips what it cannot read" {
    const testing = std.testing;
    var known: Presence = .{ .max_users = 2 };
    defer known.deinit();
    for ([_]struct { Text, i64 }{
        .{ "{\"type\":\"m.presence\",\"sender\":\"@a:x\",\"content\":{\"presence\":\"online\",\"status_msg\":\"" ++ @as([300 * 2]u8, @bitCast(@as([300][2]u8, @splat("é".*)))) ++ "\",\"last_active_ago\":5,\"currently_active\":true}}", 1 },
        .{ "{\"type\":\"m.presence\",\"sender\":\"@b:x\",\"content\":{\"presence\":\"offline\",\"status_msg\":7,\"last_active_ago\":-1,\"currently_active\":\"yes\"}}", 2 },
        .{ "{\"type\":\"m.presence\",\"sender\":\"@b:x\",\"content\":{\"presence\":\"busy\"}}", 3 },
        .{ "{\"type\":\"m.presence\",\"sender\":\"nobody\",\"content\":{\"presence\":\"online\"}}", 3 },
        .{ "{\"type\":\"m.other\",\"sender\":\"@c:x\",\"content\":{\"presence\":\"online\"}}", 3 },
        .{ "{\"type\":\"m.presence\",\"sender\":\"@c:x\",\"content\":[]}", 3 },
        .{ "7", 3 },
    }) |case| {
        const doc = try matrix.parseJson(testing.allocator, case[0]);
        defer doc.deinit();
        var news: Presence = .{};
        defer news.deinit();
        try news.add(doc.value, case[1]);
        known.merge(&news);
    }
    try testing.expectEqual(2, known.users.count());
    const first = known.users.get("@a:x").?;
    try testing.expectEqual(max_message_bytes, first.status_msg.?.len);
    try testing.expect(std.unicode.utf8ValidateSlice(first.status_msg.?));
    try testing.expect(first.presence == .online and first.last_active_ago == 5 and first.currently_active == true);
    const second = known.users.get("@b:x").?;
    try testing.expect(second.presence == .offline and second.status_msg == null and second.last_active_ago == null and second.currently_active == null);

    try known.put("@c:x", .{ .presence = .unavailable }, 4);
    try testing.expectEqual(2, known.users.count());
    try testing.expect(!known.users.contains("@a:x") and known.users.contains("@b:x"));
}
