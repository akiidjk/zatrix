//! What stands in a room's timeline, from top to bottom: the messages shown, the date or the "New
//! messages" line over each, and which share a header. Made when the messages change, not every frame.
const std = @import("std");
const Inbox = @import("../Inbox.zig");
const Clock = @import("../Clock.zig");
const TimelineRows = @This();
const gpa = std.heap.c_allocator;
const Text = []const u8;

pub const Row = struct {
    /// Null for the bar at the top and for the note of an empty room.
    message: ?usize = null,
    /// The day that starts with this message, counted as `Clock.day`.
    day: ?u64 = null,
    /// The first message that the user has not seen.
    unread: bool = false,
    /// Under the header of the message before it.
    grouped: bool = false,
    /// `Inbox.Message.position`.
    position: ?i64 = null,
};

pub const Input = struct {
    messages: []const Inbox.Message,
    /// The bar that loads older messages.
    bar: bool,
    /// The note of a room without messages.
    note: bool,
    clock: Clock,
    grouped: bool,
    /// The newest position the user saw. Null at the end of the timeline, where everything is seen.
    seen: ?i64,
    me: ?Text,
};

rows: std.ArrayList(Row) = .empty,
/// One for each row, which stays with its message.
keys: std.ArrayList(u64) = .empty,
/// The newest position in the timeline.
newest: ?i64 = null,
/// Messages of others after `Input.seen`.
new: usize = 0,
stamp: ?u64 = null,

pub fn deinit(self: *TimelineRows) void {
    self.rows.deinit(gpa);
    self.keys.deinit(gpa);
    self.* = .{};
}

/// Makes the rows again if something they depend on is not as it was. They hold indexes into
/// `input.messages`, and are empty when there is no memory.
pub fn update(self: *TimelineRows, input: Input) void {
    const now = stampOf(input);
    if (self.stamp == now) return;
    self.stamp = now;
    self.make(input) catch {
        self.rows.clearRetainingCapacity();
        self.keys.clearRetainingCapacity();
        self.stamp = null;
    };
}

/// The row with the "New messages" line.
pub fn unreadRow(self: *const TimelineRows) ?usize {
    for (self.rows.items, 0..) |row, i| if (row.unread) return i;
    return null;
}

/// The row of a message that is shown.
pub fn find(self: *const TimelineRows, messages: []const Inbox.Message, event_id: Text) ?usize {
    for (self.rows.items, 0..) |row, i| {
        if (std.mem.eql(u8, messages[row.message orelse continue].event_id orelse continue, event_id)) return i;
    }
    return null;
}

/// Made in every frame, so each message costs only a few short hashes.
fn stampOf(input: Input) u64 {
    const hash = std.hash.Wyhash.hash;
    var stamp = std.hash.int(input.messages.len);
    for ([_]?Text{ input.me, std.mem.asBytes(&[_]u64{
        @intFromBool(input.bar),
        @intFromBool(input.note),
        @backingInt(input.clock.zone),
        @intFromBool(input.grouped),
        @intFromBool(input.seen != null),
        @bitCast(input.seen orelse 0),
    }) }) |part| stamp = hash(stamp, part orelse "");
    for (input.messages) |m| {
        for ([_]?Text{ m.event_id, m.transaction_id, m.sender, m.thread_root_id }) |part| stamp = hash(stamp, part orelse "");
        stamp = hash(stamp, std.mem.asBytes(&[_]u64{
            m.timestamp_ms orelse std.math.maxInt(u64),
            @bitCast(m.position orelse -1),
            @backingInt(m.delivery),
            @intFromBool(m.reply_to != null),
            @intFromBool(m.starts_thread),
        }));
    }
    return stamp;
}

fn make(self: *TimelineRows, input: Input) !void {
    const messages = input.messages;
    self.rows.clearRetainingCapacity();
    self.keys.clearRetainingCapacity();
    self.newest = null;
    self.new = 0;
    try self.rows.ensureTotalCapacity(gpa, messages.len + 2);
    try self.keys.ensureTotalCapacity(gpa, messages.len + 2);
    for ([_]bool{ input.bar, input.note }, 0..) |there, key| if (there) {
        self.rows.appendAssumeCapacity(.{});
        self.keys.appendAssumeCapacity(key);
    };

    var ids: std.StringHashMapUnmanaged(void) = .empty;
    defer ids.deinit(gpa);
    for (messages) |m| if (m.thread_root_id != null) {
        try ids.ensureTotalCapacity(gpa, @intCast(messages.len));
        for (messages) |known| if (known.event_id) |id| ids.putAssumeCapacity(id, {});
        break;
    };

    var before: ?Inbox.Message = null;
    var unread = false;
    for (messages, 0..) |m, index| {
        const synced = if (m.delivery == .synced) m.position else null;
        if (synced) |at| self.newest = @max(at, self.newest orelse at);
        const is_new = if (m.pin != null) false else if (input.seen) |seen| synced != null and synced.? > seen and !std.mem.eql(u8, m.sender, input.me orelse "") else false;
        self.new += @intFromBool(is_new);
        // The thread pill of the root opens its replies.
        if (m.thread_root_id) |root| if (ids.contains(root)) continue;

        var row: Row = .{ .message = index, .position = m.position, .unread = is_new and !unread };
        unread = unread or is_new;
        if (m.timestamp_ms) |ms| {
            const day = input.clock.day(ms);
            const other = if (before) |b| if (b.timestamp_ms) |old| input.clock.day(old) != day else m.delivery == .synced else true;
            if (other) row.day = day;
        }
        row.grouped = input.grouped and row.day == null and !row.unread and before != null and follows(before.?, m);
        self.rows.appendAssumeCapacity(row);
        self.keys.appendAssumeCapacity(keyOf(m, index));
        before = m;
    }
}

/// Whether a message goes under the header of the one before it.
fn follows(before: Inbox.Message, m: Inbox.Message) bool {
    // What it answers is over the header, and a line about a thread has none.
    if (m.reply_to != null or before.starts_thread or m.starts_thread) return false;
    if (before.pin != null or m.pin != null or before.call != null or m.call != null) return false;
    // A row that shows how its delivery went has its own header.
    for ([_]Inbox.Delivery{ before.delivery, m.delivery }) |d| if (d == .failed or d == .queued_offline) return false;
    if (!std.mem.eql(u8, before.sender, m.sender)) return false;
    const from = before.timestamp_ms orelse return false;
    const to = m.timestamp_ms orelse return false;
    return to >= from and to - from <= Inbox.group_window_ms;
}

/// The same before and after the server has a sent message.
fn keyOf(m: Inbox.Message, index: usize) u64 {
    const id = m.transaction_id orelse m.event_id orelse return std.hash.int(index);
    return std.hash.Wyhash.hash(0, id);
}

const Sample = struct {
    at: u64,
    from: Text = "@bob:test",
    root: ?Text = null,
    delivery: Inbox.Delivery = .synced,
};

fn sample(comptime list: []const Sample) [list.len]Inbox.Message {
    var out: [list.len]Inbox.Message = undefined;
    for (list, 0..) |s, i| out[i] = .{
        .sender = s.from,
        .body = "text",
        .time = "",
        .timestamp_ms = s.at,
        .position = if (s.delivery == .synced) i + 1 else null,
        .delivery = s.delivery,
        .event_id = std.fmt.comptimePrint("${d}", .{i}),
        .thread_root_id = s.root,
    };
    return out;
}

test "messages of an author share a header for five minutes, and a day, an unread line or a failure ends it" {
    const minute = 60_000;
    const midnight = 86_400_000;
    const messages = comptime sample(&.{
        .{ .at = midnight - 20 * minute },
        .{ .at = midnight - 15 * minute },
        .{ .at = midnight - 10 * minute + 1 },
        .{ .at = midnight - 9 * minute, .from = "@eve:test" },
        .{ .at = midnight - 1 * minute, .from = "@eve:test" },
        .{ .at = midnight + 1 * minute, .from = "@eve:test" },
        .{ .at = midnight + 2 * minute, .from = "@eve:test" },
        .{ .at = midnight + 3 * minute, .from = "@eve:test" },
        .{ .at = midnight + 4 * minute, .from = "@eve:test", .delivery = .failed },
    });
    var t: TimelineRows = .{};
    defer t.deinit();
    var input: Input = .{ .messages = &messages, .bar = true, .note = false, .clock = .{ .zone = .utc }, .grouped = true, .seen = 7, .me = "@me:test" };
    t.update(input);
    try std.testing.expectEqual(10, t.rows.items.len);
    try std.testing.expectEqual(null, t.rows.items[0].message);
    for (t.rows.items[1..], [_]?u64{ 0, null, null, null, null, 1, null, null, null }, [_]bool{ false, true, false, false, false, false, true, false, false }, 0..) |row, day, grouped, i| {
        try std.testing.expectEqual(i, row.message);
        try std.testing.expectEqual(day, row.day);
        try std.testing.expectEqual(grouped, row.grouped);
        try std.testing.expectEqual(i == 7, row.unread);
    }
    try std.testing.expect(t.new == 1 and t.newest == 8);
    // Not made again while nothing changed, and made again when something did.
    t.rows.items[0].grouped = true;
    t.update(input);
    try std.testing.expect(t.rows.items[0].grouped);
    input.grouped = false;
    t.update(input);
    for (t.rows.items) |row| try std.testing.expect(!row.grouped);
}

test "a thread reply shows only where its root is not loaded, and keys stay with their messages" {
    const all = comptime sample(&.{
        .{ .at = 1 },
        .{ .at = 2, .root = "$0" },
        .{ .at = 3, .root = "$gone" },
        .{ .at = 4, .root = "$0" },
        .{ .at = 5 },
    });
    var t: TimelineRows = .{};
    defer t.deinit();
    var input: Input = .{ .messages = &all, .bar = false, .note = false, .clock = .{}, .grouped = true, .seen = 1, .me = null };
    t.update(input);
    try std.testing.expectEqual(3, t.keys.items.len);
    try std.testing.expectEqual(1, t.find(&all, "$2"));
    try std.testing.expectEqual(null, t.find(&all, "$1"));
    // The line stands over the first new message that shows, and the hidden replies count.
    try std.testing.expect(t.rows.items[1].unread and !t.rows.items[2].unread and t.new == 4);
    const kept = t.keys.items[2];
    // Without the root, its replies show.
    input.messages = all[1..];
    t.update(input);
    try std.testing.expectEqual(4, t.keys.items.len);
    try std.testing.expectEqual(kept, t.keys.items[3]);
}
