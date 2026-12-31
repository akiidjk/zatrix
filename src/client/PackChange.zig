//! Changes one image pack (MSC2545), of the account or of a room. Each change reads what the server has
//! and writes it back with everything else in it, so that nothing of other clients gets lost.
const std = @import("std");
const matrix = @import("matrix");
const AccountData = @import("AccountData.zig");
const Action = @import("Action.zig");
const Emotes = @import("Emotes.zig");
const PackChange = @This();
const Text = []const u8;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// Null for the pack of the account.
room_id: ?Text = null,
/// Tells the packs of a room apart.
state_key: Text = "",
edit: union(enum) {
    add: Add,
    update: struct { shortcode: Text, name: Text, usage: ?Usage = null },
    remove: Text,
    /// Empty for no name.
    rename: Text,
},

pub const Usage = enum { both, emoji, sticker };

pub const Add = struct {
    /// A local picture, which is uploaded for everyone to see.
    path: Text,
    /// Another number follows if the pack has the name already.
    shortcode: Text,
    usage: Usage = .both,
    /// For a pack that is new.
    pack_name: ?Text = null,
};

/// A picture that is on the server.
pub const Uploaded = struct { url: Text, mimetype: Text, size: u64, w: u64, h: u64 };

pub fn run(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, change: PackChange, uploaded: ?Uploaded) !Action.Outcome {
    const room_id = change.room_id orelse {
        var content = switch (try AccountData.read(io, a, http, session, Emotes.own_type)) {
            .object => |object| object,
            .failed => |failure| return .{ .failed = failure },
        };
        if (try change.apply(a, &content, uploaded)) |kind| return .{ .failed = .{ .kind = kind } };
        return full(try AccountData.write(io, a, http, session, Emotes.own_type, content));
    };
    // The older name is the one that most clients read.
    var event_type: Text = Emotes.room_types[Emotes.room_types.len - 1];
    var content: ObjectMap = .empty;
    for (Emotes.room_types) |known| switch (try matrix.rooms.getState(http, a, session, .{ .room_id = room_id, .event_type = known, .state_key = change.state_key }, .{})) {
        .content => |bytes| {
            event_type = known;
            content = switch (try AccountData.parse(a, bytes)) {
                .object => |object| object,
                .failed => |failure| return .{ .failed = failure },
            };
            break;
        },
        .failed => |reason| {
            const failure: Action.Failure = .from(reason, io);
            if (failure.kind != .not_found) return .{ .failed = failure };
        },
    };
    if (try change.apply(a, &content, uploaded)) |kind| return .{ .failed = .{ .kind = kind } };
    return switch (try matrix.rooms.putState(http, a, session, .{
        .room_id = room_id,
        .event_type = event_type,
        .state_key = change.state_key,
        .content = try std.json.Stringify.valueAlloc(a, Value{ .object = content }, .{}),
    }, .{})) {
        .sent => .done,
        .failed => |reason| full(.{ .failed = .from(reason, io) }),
    };
}

/// Enables or disables a room/Space image pack across all rooms for this user via MSC2545
/// account_data (`m.image_pack.rooms` / `im.ponies.emote_rooms`), keeping unrelated entries intact.
pub fn setGlobal(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, room_id: Text, state_key: Text, enabled: bool) !Action.Outcome {
    if (!enabled) {
        for (Emotes.reference_types) |event_type| {
            var content = switch (try AccountData.read(io, a, http, session, event_type)) {
                .object => |object| object,
                .failed => |failure| return .{ .failed = failure },
            };
            if (!try applyGlobal(a, &content, room_id, state_key, false)) continue;
            const outcome = try AccountData.write(io, a, http, session, event_type, content);
            if (outcome == .failed) return outcome;
        }
        return .done;
    }
    const stable = Emotes.reference_types[0];
    const legacy = Emotes.reference_types[Emotes.reference_types.len - 1];
    var stable_content = switch (try AccountData.read(io, a, http, session, stable)) {
        .object => |object| object,
        .failed => |failure| return .{ .failed = failure },
    };
    var legacy_content = switch (try AccountData.read(io, a, http, session, legacy)) {
        .object => |object| object,
        .failed => |failure| return .{ .failed = failure },
    };
    return switch (chooseGlobalTarget(stable_content, legacy_content, room_id, state_key)) {
        .already_enabled => .done,
        .stable => {
            _ = try applyGlobal(a, &stable_content, room_id, state_key, true);
            return full(try AccountData.write(io, a, http, session, stable, stable_content));
        },
        .legacy => {
            _ = try applyGlobal(a, &legacy_content, room_id, state_key, true);
            return full(try AccountData.write(io, a, http, session, legacy, legacy_content));
        },
    };
}

const GlobalTarget = enum { already_enabled, stable, legacy };

fn hasRoomsObject(content: ObjectMap) bool {
    const rooms = content.get("rooms") orelse return false;
    return rooms == .object;
}

fn hasRoomPack(content: ObjectMap, room_id: Text, state_key: Text) bool {
    const rooms = content.get("rooms") orelse return false;
    if (rooms != .object) return false;
    const keys = rooms.object.get(room_id) orelse return false;
    return keys == .object and keys.object.contains(state_key);
}

/// Matrix v1.19 standardized `m.image_pack.rooms`: default to it on fresh, stable-only, and mixed
/// accounts, while staying on `im.ponies.emote_rooms` for legacy-only accounts.
fn chooseGlobalTarget(stable: ObjectMap, legacy: ObjectMap, room_id: Text, state_key: Text) GlobalTarget {
    if (hasRoomPack(stable, room_id, state_key) or hasRoomPack(legacy, room_id, state_key)) return .already_enabled;
    if (!hasRoomsObject(stable) and hasRoomsObject(legacy)) return .legacy;
    return .stable;
}

/// Mutates a `m.image_pack.rooms` / `im.ponies.emote_rooms` object in place. Returns true when changed.
fn applyGlobal(a: std.mem.Allocator, content: *ObjectMap, room_id: Text, state_key: Text, enabled: bool) error{OutOfMemory}!bool {
    if (enabled) {
        const rooms = try child(a, content, "rooms");
        const keys = try child(a, rooms, room_id);
        if (keys.contains(state_key)) return false;
        try keys.put(a, state_key, .{ .object = .empty });
        return true;
    }
    const rooms_val = content.getPtr("rooms") orelse return false;
    if (rooms_val.* != .object) return false;
    const keys_val = rooms_val.object.getPtr(room_id) orelse return false;
    if (keys_val.* != .object) return false;
    if (!keys_val.object.orderedRemove(state_key)) return false;
    if (keys_val.object.count() == 0) _ = rooms_val.object.orderedRemove(room_id);
    return true;
}

/// The list itself is too large, and not a picture.
fn full(outcome: Action.Outcome) Action.Outcome {
    var next = outcome;
    if (next == .failed and next.failed.kind == .too_large) next.failed.kind = .pack_full;
    return next;
}

/// Changes only `content`. Returns why it cannot.
fn apply(change: PackChange, a: std.mem.Allocator, content: *ObjectMap, uploaded: ?Uploaded) error{OutOfMemory}!?Action.Failure.Kind {
    switch (change.edit) {
        .add => |add| {
            const file = uploaded orelse return .invalid_request;
            if (!Emotes.isShortcode(add.shortcode)) return .invalid_request;
            const images = try child(a, content, "images");
            var name = add.shortcode;
            var n: usize = 2;
            while (images.contains(name)) : (n += 1) name = try std.fmt.allocPrint(a, "{s}-{d}", .{ add.shortcode, n });
            var image: ObjectMap = .empty;
            try image.put(a, "url", .{ .string = file.url });
            const info = try child(a, &image, "info");
            try info.put(a, "mimetype", .{ .string = file.mimetype });
            for ([_]Text{ "size", "w", "h" }, [_]u64{ file.size, file.w, file.h }) |key, value| try info.put(a, key, .{ .integer = @intCast(value) });
            try setUsage(a, &image, add.usage);
            try images.put(a, name, .{ .object = image });
            if (add.pack_name) |title| {
                const about = try child(a, content, "pack");
                if (!about.contains("display_name")) try about.put(a, "display_name", .{ .string = title });
            }
        },
        .update => |update| {
            if (!Emotes.isShortcode(update.name)) return .invalid_request;
            const images = try child(a, content, "images");
            const at = images.getIndex(update.shortcode) orelse return .not_found;
            const is_renamed = !std.mem.eql(u8, update.shortcode, update.name);
            if (is_renamed and images.contains(update.name)) return .name_taken;
            if (update.usage) |usage| {
                if (images.values()[at] != .object) return .not_found;
                try setUsage(a, &images.values()[at].object, usage);
            }
            if (!is_renamed) return null;
            // It keeps its place.
            var next: ObjectMap = .empty;
            for (images.keys(), images.values(), 0..) |key, value, i| try next.put(a, if (i == at) update.name else key, value);
            images.* = next;
        },
        .remove => |shortcode| _ = (try child(a, content, "images")).orderedRemove(shortcode),
        .rename => |title| {
            const about = try child(a, content, "pack");
            if (title.len > 0) try about.put(a, "display_name", .{ .string = title }) else _ = about.orderedRemove("display_name");
        },
    }
    return null;
}

/// The object with this key, made if there is none.
fn child(a: std.mem.Allocator, object: *ObjectMap, key: Text) error{OutOfMemory}!*ObjectMap {
    const entry = try object.getOrPut(a, key);
    if (!entry.found_existing or entry.value_ptr.* != .object) entry.value_ptr.* = .{ .object = .empty };
    return &entry.value_ptr.object;
}

/// Keeps uses that are not known here.
fn setUsage(a: std.mem.Allocator, image: *ObjectMap, usage: Usage) error{OutOfMemory}!void {
    var list: std.json.Array = .init(a);
    if (usage != .sticker) try list.append(.{ .string = "emoticon" });
    if (usage != .emoji) try list.append(.{ .string = "sticker" });
    if (image.get("usage")) |old| if (old == .array) for (old.array.items) |item| {
        if (item == .string and (std.mem.eql(u8, item.string, "emoticon") or std.mem.eql(u8, item.string, "sticker"))) continue;
        try list.append(item);
    };
    try image.put(a, "usage", .{ .array = list });
}

/// What the name of a file gives for a shortcode.
pub fn shortcodeOf(a: std.mem.Allocator, path: Text) error{OutOfMemory}!Text {
    const name = try a.dupe(u8, std.fs.path.stem(path));
    for (name) |*char| if (char.* < 0x80 and !std.ascii.isAlphanumeric(char.*) and char.* != '-') {
        char.* = '_';
    };
    // Room for a number after it.
    var len = @min(name.len, Emotes.max_shortcode - 8);
    while (len > 0 and len < name.len and name[len] & 0xc0 == 0x80) len -= 1;
    return if (len == 0 or !std.unicode.utf8ValidateSlice(name[0..len])) "picture" else name[0..len];
}

test "changes keep what others put into the pack" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var content = (try AccountData.parse(a,
        \\{"x":1.0,"pack":{"display_name":"Cats","by":"me"},"images":{"one":{"url":"mxc://a/1","usage":["emoticon","odd"],"y":2},"two":{"url":"mxc://a/2"}}}
    )).object;
    const file: Uploaded = .{ .url = "mxc://a/3", .mimetype = "image/png", .size = 9, .w = 2, .h = 3 };
    try std.testing.expectEqual(null, try (PackChange{ .edit = .{ .add = .{ .path = "", .shortcode = "two", .usage = .sticker, .pack_name = "Other" } } }).apply(a, &content, file));
    try std.testing.expectEqual(null, try (PackChange{ .edit = .{ .update = .{ .shortcode = "one", .name = "first", .usage = .sticker } } }).apply(a, &content, null));
    try std.testing.expectEqual(null, try (PackChange{ .edit = .{ .remove = "two" } }).apply(a, &content, null));
    try std.testing.expectEqual(.name_taken, try (PackChange{ .edit = .{ .update = .{ .shortcode = "first", .name = "two-2" } } }).apply(a, &content, null));
    try std.testing.expectEqual(.not_found, try (PackChange{ .edit = .{ .update = .{ .shortcode = "two", .name = "three" } } }).apply(a, &content, null));
    try std.testing.expectEqual(.invalid_request, try (PackChange{ .edit = .{ .update = .{ .shortcode = "first", .name = "a b" } } }).apply(a, &content, null));
    try std.testing.expectEqualStrings(
        \\{"x":1.0,"pack":{"display_name":"Cats","by":"me"},"images":{"first":{"url":"mxc://a/1","usage":["sticker","odd"],"y":2},"two-2":{"url":"mxc://a/3","info":{"mimetype":"image/png","size":9,"w":2,"h":3},"usage":["sticker"]}}}
    , try std.json.Stringify.valueAlloc(a, Value{ .object = content }, .{}));
    try std.testing.expectEqual(null, try (PackChange{ .edit = .{ .rename = "" } }).apply(a, &content, null));
    try std.testing.expect(!content.get("pack").?.object.contains("display_name") and content.get("pack").?.object.contains("by"));
}

test "a file gives a shortcode that can be typed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var long: [160]u8 = undefined;
    for (&long, 0..) |*byte, i| byte.* = "è"[i % 2];
    for ([_][2]Text{
        .{ "/tmp/party cat.png", "party_cat" },
        .{ "caffè:1.gif", "caffè_1" },
        .{ "/x/.png", "_png" },
        .{ "", "picture" },
        .{ &long, long[0..92] },
    }) |case| {
        const name = try shortcodeOf(a, case[0]);
        try std.testing.expectEqualStrings(case[1], name);
        try std.testing.expect(Emotes.isShortcode(name));
    }
}

test "applyGlobal adds and removes room pack references without losing other data" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var content = (try AccountData.parse(a,
        \\{"org.other":1,"rooms":{"!keep:test":{"a":{}}}}
    )).object;
    try std.testing.expect(try applyGlobal(a, &content, "!room:test", "", true));
    try std.testing.expect(!try applyGlobal(a, &content, "!room:test", "", true));
    try std.testing.expect(try applyGlobal(a, &content, "!room:test", "cats", true));
    try std.testing.expectEqualStrings(
        \\{"org.other":1,"rooms":{"!keep:test":{"a":{}},"!room:test":{"":{},"cats":{}}}}
    , try std.json.Stringify.valueAlloc(a, Value{ .object = content }, .{}));
    try std.testing.expect(try applyGlobal(a, &content, "!room:test", "", false));
    try std.testing.expect(!try applyGlobal(a, &content, "!room:test", "", false));
    try std.testing.expectEqualStrings(
        \\{"org.other":1,"rooms":{"!keep:test":{"a":{}},"!room:test":{"cats":{}}}}
    , try std.json.Stringify.valueAlloc(a, Value{ .object = content }, .{}));
    try std.testing.expect(try applyGlobal(a, &content, "!room:test", "cats", false));
    try std.testing.expectEqualStrings(
        \\{"org.other":1,"rooms":{"!keep:test":{"a":{}}}}
    , try std.json.Stringify.valueAlloc(a, Value{ .object = content }, .{}));
}

test "chooseGlobalTarget uses stable m.image_pack.rooms on fresh, stable and mixed accounts, legacy on legacy-only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = ObjectMap.empty;
    const with_other = (try AccountData.parse(a, "{\"rooms\":{\"!other:test\":{\"a\":{}}}}")).object;
    const with_target = (try AccountData.parse(a, "{\"rooms\":{\"!room:test\":{\"k\":{}}}}")).object;
    // Fresh account -> Matrix v1.19 stable event type.
    try std.testing.expectEqual(.stable, chooseGlobalTarget(empty, empty, "!room:test", "k"));
    // Stable-only account -> stable.
    try std.testing.expectEqual(.stable, chooseGlobalTarget(with_other, empty, "!room:test", "k"));
    // Legacy-only account -> preserve legacy compatibility.
    try std.testing.expectEqual(.legacy, chooseGlobalTarget(empty, with_other, "!room:test", "k"));
    // Mixed account -> stable.
    try std.testing.expectEqual(.stable, chooseGlobalTarget(with_other, with_other, "!room:test", "k"));
    // Already enabled in either event -> no-op.
    try std.testing.expectEqual(.already_enabled, chooseGlobalTarget(with_target, empty, "!room:test", "k"));
    try std.testing.expectEqual(.already_enabled, chooseGlobalTarget(empty, with_target, "!room:test", "k"));
}
