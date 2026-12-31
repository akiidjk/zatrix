//! The user's own sections of the room list as Element keeps them. A room is in one by a tag of
//! `m.tag`, and the names and the order are in the account data that holds the settings of Element.
const std = @import("std");
const matrix = @import("matrix");
const AccountData = @import("AccountData.zig");
const Action = @import("Action.zig");
const Text = []const u8;
const Value = std.json.Value;

pub const event_type = "im.vector.web.settings";
const names_field = "RoomList.CustomSectionData";
const order_field = "RoomList.OrderedCustomSections";
const prefix = "element.io.section.";
/// Where the rooms without a section are, in the order.
const rooms_mark = "chats";

pub const Section = struct { tag: Text, name: Text };

pub const Change = union(enum) {
    create: Section,
    rename: Section,
    /// The tag. Taking it from the rooms is up to the caller.
    delete: Text,
};

pub fn isTag(tag: Text) bool {
    return tag.len > prefix.len and std.mem.startsWith(u8, tag, prefix);
}

pub fn newTag(io: std.Io, a: std.mem.Allocator) error{OutOfMemory}!Text {
    var id: [16]u8 = undefined;
    io.random(&id);
    // A UUID of version 4, like those of Element.
    id[6] = id[6] & 0x0f | 0x40;
    id[8] = id[8] & 0x3f | 0x80;
    return std.fmt.allocPrint(a, prefix ++ "{x}-{x}-{x}-{x}-{x}", .{ id[0..4], id[4..6], id[6..8], id[8..10], id[10..] });
}

pub fn indexOf(sections: []const Section, tag: Text) ?usize {
    return for (sections, 0..) |section, index| {
        if (std.mem.eql(u8, section.tag, tag)) break index;
    } else null;
}

/// The sections in the order of the user. The result lives in the arena `a`.
pub fn list(a: std.mem.Allocator, store: *const matrix.SyncStore) error{OutOfMemory}![]const Section {
    const raw = store.account_data.get(.{ .event_type = event_type }) orelse return &.{};
    const doc = matrix.parseJson(std.heap.c_allocator, raw.bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => &.{},
    };
    defer doc.deinit();
    return ordered(a, if (doc.value == .object) doc.value.object.get("content") orelse return &.{} else return &.{});
}

fn ordered(a: std.mem.Allocator, content: Value) error{OutOfMemory}![]const Section {
    const names = if (content == .object) content.object.get(names_field) orelse return &.{} else return &.{};
    if (names != .object) return &.{};
    var found: std.ArrayList(Section) = .empty;
    if (content.object.get(order_field)) |order| if (order == .array) for (order.array.items) |tag| {
        if (tag == .string) try add(a, &found, names.object, tag.string);
    };
    for (names.object.keys()) |tag| try add(a, &found, names.object, tag);
    return found.items;
}

fn add(a: std.mem.Allocator, found: *std.ArrayList(Section), names: std.json.ObjectMap, tag: Text) error{OutOfMemory}!void {
    if (!isTag(tag) or indexOf(found.items, tag) != null) return;
    const entry = names.get(tag) orelse return;
    const name = if (entry == .object) entry.object.get("name") orelse return else return;
    if (name != .string) return;
    const trimmed = std.mem.trim(u8, name.string, " \t\r\n");
    if (trimmed.len == 0) return;
    try found.append(a, .{ .tag = try a.dupe(u8, tag), .name = try a.dupe(u8, trimmed) });
}

/// Makes the change in the settings that the server has.
pub fn run(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, change: Change) !Action.Outcome {
    var root = switch (try AccountData.read(io, a, http, session, event_type)) {
        .object => |object| object,
        .failed => |failure| return .{ .failed = failure },
    };
    try apply(a, &root, change);
    return AccountData.write(io, a, http, session, event_type, root);
}

fn apply(a: std.mem.Allocator, root: *std.json.ObjectMap, change: Change) error{OutOfMemory}!void {
    var names: std.json.ObjectMap = if (root.get(names_field)) |old| if (old == .object) old.object else .empty else .empty;
    var order: std.json.Array = if (root.get(order_field)) |old| if (old == .array) old.array else .init(a) else .init(a);
    switch (change) {
        .create => |section| {
            var entry: std.json.ObjectMap = .empty;
            try entry.put(a, "tag", .{ .string = section.tag });
            try entry.put(a, "name", .{ .string = section.name });
            try names.put(a, section.tag, .{ .object = entry });
            try order.insert(find(order, rooms_mark) orelse order.items.len, .{ .string = section.tag });
        },
        // Another client can have deleted it meanwhile.
        .rename => |section| if (names.getPtr(section.tag)) |entry| if (entry.* == .object) try entry.object.put(a, "name", .{ .string = section.name }),
        .delete => |tag| {
            _ = names.orderedRemove(tag);
            while (find(order, tag)) |index| _ = order.orderedRemove(index);
        },
    }
    try root.put(a, names_field, .{ .object = names });
    try root.put(a, order_field, .{ .array = order });
}

fn find(order: std.json.Array, tag: Text) ?usize {
    return for (order.items, 0..) |item, index| {
        if (item == .string and std.mem.eql(u8, item.string, tag)) break index;
    } else null;
}

test "changes keep what Element wrote, and damaged settings start over" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = prefix ++ "1";
    var root = (try AccountData.parse(a, "{\"x\":1.50,\"RoomList.OrderedCustomSections\":[\"chats\",7],\"RoomList.CustomSectionData\":[]}")).object;
    try apply(a, &root, .{ .create = .{ .tag = one, .name = "Work" } });
    try apply(a, &root, .{ .rename = .{ .tag = one, .name = "Ops" } });
    try apply(a, &root, .{ .rename = .{ .tag = prefix ++ "gone", .name = "No" } });
    try std.testing.expectEqualStrings(
        \\{"x":1.50,"RoomList.OrderedCustomSections":["element.io.section.1","chats",7],"RoomList.CustomSectionData":{"element.io.section.1":{"tag":"element.io.section.1","name":"Ops"}}}
    , try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{}));
    const sections = try ordered(a, .{ .object = root });
    try std.testing.expectEqual(1, sections.len);
    try std.testing.expectEqualStrings("Ops", sections[0].name);
    try apply(a, &root, .{ .delete = one });
    try std.testing.expectEqual(0, (try ordered(a, .{ .object = root })).len);

    const tag = try newTag(std.testing.io, a);
    try std.testing.expect(isTag(tag) and tag.len == prefix.len + 36 and tag[prefix.len + 14] == '4');
    try std.testing.expect(!isTag(prefix) and !isTag("u.work"));
}
