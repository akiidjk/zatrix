//! The emojis that the user used lately, in the account data that Element reads and writes too:
//! `{"recent_emoji":[["👍",3],["🎉",1]]}`, the last one used first, each with how often it was.
const std = @import("std");
const matrix = @import("matrix");
const AccountData = @import("AccountData.zig");
const Action = @import("Action.zig");
const Text = []const u8;
const Value = std.json.Value;

const event_type = "io.element.recent_emoji";
const field = "recent_emoji";
/// As in Element.
const max_stored = 100;

pub const Used = struct {
    key: Text,
    count: u64,

    fn more(_: void, x: Used, y: Used) bool {
        return x.count > y.count;
    }
};

/// Those used most come first, and of these the last one used. The result lives in the arena `a`.
pub fn list(a: std.mem.Allocator, store: *const matrix.SyncStore) error{OutOfMemory}![]const Used {
    const raw = store.account_data.get(.{ .event_type = event_type }) orelse return &.{};
    const doc = matrix.parseJson(std.heap.c_allocator, raw.bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => &.{},
    };
    defer doc.deinit();
    const content = if (doc.value == .object) doc.value.object.get("content") orelse return &.{} else return &.{};
    return ranked(a, content);
}

fn ranked(a: std.mem.Allocator, content: Value) error{OutOfMemory}![]const Used {
    const items = if (content == .object) content.object.get(field) orelse return &.{} else return &.{};
    if (items != .array) return &.{};
    var found: std.ArrayList(Used) = .empty;
    for (items.array.items) |item| {
        const key = keyOf(item) orelse continue;
        if (found.items.len == max_stored) break;
        try found.append(a, .{ .key = try a.dupe(u8, key), .count = countOf(item) });
    }
    std.mem.sort(Used, found.items, {}, Used.more);
    return found.items;
}

fn keyOf(item: Value) ?Text {
    if (item != .array or item.array.items.len < 2 or item.array.items[0] != .string) return null;
    return item.array.items[0].string;
}

fn countOf(item: Value) u64 {
    return switch (item.array.items[1]) {
        .integer => |n| std.math.cast(u64, n) orelse 0,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch 0,
        else => 0,
    };
}

/// Counts one more use in the list that the server has.
pub fn use(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, key: Text) !Action.Outcome {
    var root = switch (try AccountData.read(io, a, http, session, event_type)) {
        .object => |object| object,
        .failed => |failure| return .{ .failed = failure },
    };
    try count(a, &root, key);
    return AccountData.write(io, a, http, session, event_type, root);
}

fn count(a: std.mem.Allocator, root: *std.json.ObjectMap, key: Text) error{OutOfMemory}!void {
    var next: std.json.Array = .init(a);
    var used: std.json.Array = .init(a);
    try used.append(.{ .string = key });
    try used.append(.{ .integer = 1 });
    try next.append(.{ .array = used });
    if (root.get(field)) |old| if (old == .array) for (old.array.items) |item| {
        if (std.mem.eql(u8, keyOf(item) orelse "", key)) {
            next.items[0].array.items[1] = .{ .integer = std.math.cast(i64, countOf(item) +| 1) orelse 1 };
        } else if (next.items.len < max_stored) try next.append(item);
    };
    try root.put(a, field, .{ .array = next });
}

test "a use counts and comes first, and what others wrote stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = (try AccountData.parse(a, "{\"other\":1.50,\"recent_emoji\":[[\"🎉\",2],[\"👍\",2],[\":cat:\",1,true],7]}")).object;
    const before = try ranked(a, .{ .object = root });
    try std.testing.expectEqual(3, before.len);
    try std.testing.expectEqualStrings("🎉", before[0].key);
    try count(a, &root, "👍");
    try count(a, &root, "👀");
    try std.testing.expectEqualStrings(
        \\{"other":1.50,"recent_emoji":[["👀",1],["👍",3],["🎉",2],[":cat:",1,true],7]}
    , try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{}));
    const after = try ranked(a, .{ .object = root });
    for ([_]Text{ "👍", "🎉", "👀", ":cat:" }, after) |wanted, used| try std.testing.expectEqualStrings(wanted, used.key);

    // A list that cannot be read starts over.
    var odd = (try AccountData.parse(a, "{\"recent_emoji\":{}}")).object;
    try std.testing.expectEqual(0, (try ranked(a, .{ .object = odd })).len);
    try count(a, &odd, "👍");
    try std.testing.expectEqual(1, (try ranked(a, .{ .object = odd })).len);
    try std.testing.expect(try AccountData.parse(a, "[]") == .failed);
}
