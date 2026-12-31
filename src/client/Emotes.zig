//! Packs of custom emojis and stickers (MSC2545): the own pack of the account, those of rooms that it
//! turned on everywhere, and those of the open room. Read with the stable and the older names.
const std = @import("std");
const matrix = @import("matrix");
const Markdown = @import("Markdown.zig");
const Inbox = @import("../Inbox.zig");
const Text = []const u8;
const Value = std.json.Value;
// For what is read only once, so that it does not stay with the snapshot.
const scratch = std.heap.c_allocator;

pub const own_type = "im.ponies.user_emotes";
/// The stable name comes first, and wins.
pub const room_types = [_]Text{ "m.room.image_pack", "im.ponies.room_emotes" };
pub const reference_types = [_]Text{ "m.image_pack.rooms", "im.ponies.emote_rooms" };

/// The largest number that every JSON reader keeps.
const max_info = 1 << 53;

pub const Image = struct {
    shortcode: Text,
    /// Always a valid `mxc://` address, of a file that is not encrypted.
    url: Text,
    /// What it shows, or the shortcode.
    body: Text,
    emoji: bool = true,
    sticker: bool = true,
    mimetype: ?Text = null,
    size: ?u64 = null,
    w: ?u64 = null,
    h: ?u64 = null,
};

pub const Scope = enum {
    /// Account-wide personal pack (`im.ponies.user_emotes`).
    personal,
    /// Pack from a room or Space enabled globally in user account_data (`m.image_pack.rooms` / `im.ponies.emote_rooms`).
    global_room,
    /// Pack defined in the open room.
    room,
    /// Pack defined in a Space that contains the open room.
    space,
};

pub const Pack = struct {
    /// Tells packs apart.
    id: Text,
    /// Null for the own pack without a name.
    name: ?Text,
    /// The name is its own, and not that of its room.
    is_named: bool = false,
    scope: Scope = .personal,
    /// Room or Space that owns this pack, null for the account's personal pack.
    room_id: ?Text = null,
    /// State key inside `room_id`, empty for the default pack.
    state_key: Text = "",
    /// Display title of `room_id`, when known.
    room_name: ?Text = null,
    images: []const Image,
};

/// Whether `(room_id, state_key)` is enabled across all rooms in `global_packs`.
pub fn isGlobal(global_packs: []const Pack, room_id: Text, state_key: Text) bool {
    for (global_packs) |pack| {
        if (pack.scope != .global_room) continue;
        const rid = pack.room_id orelse continue;
        if (std.mem.eql(u8, rid, room_id) and std.mem.eql(u8, pack.state_key, state_key)) return true;
    }
    return false;
}

/// What the account can use in every room.
pub fn everywhere(a: std.mem.Allocator, store: *const matrix.SyncStore) error{OutOfMemory}![]const Pack {
    var packs: std.ArrayList(Pack) = .empty;
    if (try contentOf(store.account_data.get(.{ .event_type = own_type }))) |doc| {
        defer doc.deinit();
        if (try parse(a, contentIn(doc), "own", null)) |pack| try packs.append(a, pack);
    }
    for (reference_types) |event_type| {
        const doc = try contentOf(store.account_data.get(.{ .event_type = event_type })) orelse continue;
        defer doc.deinit();
        const rooms = object(contentIn(doc), "rooms") orelse continue;
        for (rooms.keys(), rooms.values()) |room_id, keys| {
            const room = store.rooms.getPtr(room_id) orelse continue;
            // Without a state key, the room is only known.
            if (room.membership != .join or keys != .object) continue;
            for (keys.object.keys()) |state_key| try add(a, &packs, room, room_id, state_key, .global_room);
        }
    }
    return packs.items;
}

/// The packs of one room or Space. Its title stands for a pack without a name.
pub fn ofRoom(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, room_id: Text, is_space: bool) error{OutOfMemory}![]const Pack {
    var packs: std.ArrayList(Pack) = .empty;
    const scope: Scope = if (is_space) .space else .room;
    for (room.state.keys()) |key| for (room_types) |event_type| {
        if (std.mem.eql(u8, key.event_type, event_type)) try add(a, &packs, room, room_id, key.state_key, scope);
    };
    return packs.items;
}

/// All emojis, each by a name of its own, so that a text says which one it means. The first one of a
/// shortcode keeps it. Another picture gets a part that its address gives, like `:cat~1f2e3d4c:`, which
/// stays the same when packs come and go.
pub fn emojis(a: std.mem.Allocator, lists: []const []const Pack) error{OutOfMemory}![]const Markdown.Emote {
    var out: std.ArrayList(Markdown.Emote) = .empty;
    var taken: std.StringHashMapUnmanaged(Text) = .empty;
    for (lists) |packs| for (packs) |pack| for (pack.images) |image| {
        if (!image.emoji) continue;
        const first = try taken.getOrPut(a, image.shortcode);
        if (!first.found_existing) {
            first.value_ptr.* = image.url;
            try out.append(a, .{ .shortcode = image.shortcode, .url = image.url });
            continue;
        }
        if (std.mem.eql(u8, first.value_ptr.*, image.url)) continue;
        const name = try std.fmt.allocPrint(a, "{s}~{x:0>8}", .{ image.shortcode, @as(u32, @truncate(std.hash.Wyhash.hash(0, image.url))) });
        // A pack can have even that name. Then it is that one.
        const other = try taken.getOrPut(a, name);
        if (other.found_existing) continue;
        other.value_ptr.* = image.url;
        try out.append(a, .{ .shortcode = name, .url = image.url, .name = image.shortcode });
    };
    return out.items;
}

/// What stands for this emoji between two colons.
pub fn typedName(a: std.mem.Allocator, lists: []const []const Pack, image: Image) error{OutOfMemory}!Text {
    for (try emojis(a, lists)) |emote| {
        if (std.mem.eql(u8, emote.url, image.url) and std.mem.eql(u8, emote.name orelse emote.shortcode, image.shortcode)) return emote.shortcode;
    }
    return image.shortcode;
}

fn add(a: std.mem.Allocator, packs: *std.ArrayList(Pack), room: *const matrix.SyncStore.Room, room_id: Text, state_key: Text, scope: Scope) error{OutOfMemory}!void {
    const id = try std.fmt.allocPrint(a, "{s}/{s}", .{ room_id, state_key });
    for (packs.items) |pack| if (std.mem.eql(u8, pack.id, id)) return;
    const raw = for (room_types) |event_type| {
        if (room.stateEvent(event_type, state_key)) |raw| break raw;
    } else return;
    const doc = try contentOf(raw) orelse return;
    defer doc.deinit();
    const owned_room_id = try a.dupe(u8, room_id);
    // Pass the arena-owned room ID so Inbox.title cannot return a slice into the temporary JSON doc.
    const room_title = Inbox.title(a, room, owned_room_id) catch owned_room_id;
    if (try parse(a, contentIn(doc), id, room_title)) |parsed| {
        var pack = parsed;
        pack.scope = scope;
        pack.room_id = owned_room_id;
        pack.state_key = try a.dupe(u8, state_key);
        pack.room_name = room_title;
        try packs.append(a, pack);
    }
}

/// An event whose content `contentIn` gives.
fn contentOf(event: ?matrix.sync.RawEvent) error{OutOfMemory}!?std.json.Parsed(Value) {
    return matrix.parseJson(scratch, (event orelse return null).bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn contentIn(doc: std.json.Parsed(Value)) Value {
    return if (doc.value == .object) doc.value.object.get("content") orelse .null else .null;
}

pub const max_shortcode = 100;

/// A colon would end it early, and what is empty cannot be written.
pub fn isShortcode(text: Text) bool {
    return text.len > 0 and text.len <= max_shortcode and std.mem.findAny(u8, text, ": \t\r\n") == null;
}

/// Null for a pack without a usable image. The result lives in the arena `a`.
pub fn parse(a: std.mem.Allocator, content: Value, id: Text, fallback: ?Text) error{OutOfMemory}!?Pack {
    const images = object(content, "images") orelse return null;
    const about: Value = if (object(content, "pack")) |about| .{ .object = about } else .null;
    const usual = usage(about) orelse Usage{ true, true };
    var out: std.ArrayList(Image) = .empty;
    for (images.keys(), images.values()) |shortcode, value| {
        if (!isShortcode(shortcode)) continue;
        const uri = matrix.MxcUri.parse(string(value, "url") orelse continue) catch continue;
        const emoji, const sticker = usage(value) orelse usual;
        const info: Value = if (object(value, "info")) |info| .{ .object = info } else .null;
        try out.append(a, .{
            .shortcode = try a.dupe(u8, shortcode),
            .url = try a.dupe(u8, uri.bytes),
            .body = try a.dupe(u8, string(value, "body") orelse shortcode),
            .emoji = emoji,
            .sticker = sticker,
            .mimetype = if (string(info, "mimetype")) |mimetype| try a.dupe(u8, mimetype) else null,
            .size = number(info, "size"),
            .w = number(info, "w"),
            .h = number(info, "h"),
        });
    }
    if (out.items.len == 0) return null;
    const given = string(about, "display_name");
    const name = given orelse fallback;
    return .{ .id = id, .name = if (name) |text| try a.dupe(u8, text) else null, .is_named = given != null, .images = out.items };
}

/// Whether it is for emojis, and for stickers.
const Usage = struct { bool, bool };

fn usage(value: Value) ?Usage {
    const list = if (value == .object) value.object.get("usage") orelse return null else return null;
    if (list != .array or list.array.items.len == 0) return null;
    var found: Usage = .{ false, false };
    for (list.array.items) |item| if (item == .string) {
        if (std.mem.eql(u8, item.string, "emoticon")) found[0] = true;
        if (std.mem.eql(u8, item.string, "sticker")) found[1] = true;
    };
    return found;
}

fn object(value: Value, key: Text) ?std.json.ObjectMap {
    const found = if (value == .object) value.object.get(key) orelse return null else return null;
    return if (found == .object) found.object else null;
}

fn string(value: Value, key: Text) ?Text {
    const found = if (value == .object) value.object.get(key) orelse return null else return null;
    return if (found == .string and std.mem.trim(u8, found.string, " \t\r\n").len > 0) found.string else null;
}

fn number(value: Value, key: Text) ?u64 {
    const found = if (value == .object) value.object.get(key) orelse return null else return null;
    const n = switch (found) {
        .integer => |n| std.math.cast(u64, n) orelse return null,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch return null,
        else => return null,
    };
    return if (n < max_info) n else null;
}

test "a pack gives its usable images with what each is for" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try matrix.parseJson(a,
        \\{"pack":{"display_name":"Cats","usage":["emoticon"]},"images":{
        \\"wave":{"url":"mxc://x.test/wave","body":"A cat waves","info":{"w":64,"h":48,"size":900,"mimetype":"image/png"}},
        \\"nap":{"url":"mxc://x.test/nap","usage":["sticker"]},
        \\"spy":{"url":"https://x.test/spy"},"no":{},"a b":{"url":"mxc://x.test/b"},"":{"url":"mxc://x.test/c"},"bad":7}}
    );
    const pack = (try parse(a, doc.value, "own", null)).?;
    try std.testing.expectEqualStrings("Cats", pack.name.?);
    try std.testing.expectEqual(2, pack.images.len);
    try std.testing.expectEqualDeep(Image{ .shortcode = "wave", .url = "mxc://x.test/wave", .body = "A cat waves", .emoji = true, .sticker = false, .mimetype = "image/png", .size = 900, .w = 64, .h = 48 }, pack.images[0]);
    try std.testing.expect(!pack.images[1].emoji and pack.images[1].sticker);
    try std.testing.expectEqualStrings("nap", pack.images[1].body);
    const known = try emojis(a, &.{&.{pack}});
    try std.testing.expectEqual(1, known.len);
    try std.testing.expectEqualStrings("wave", known[0].shortcode);
    for ([_]Text{ "{}", "[]", "{\"images\":[]}", "{\"images\":{\"a\":{\"url\":\"mxc://\"}}}" }) |bad|
        try std.testing.expectEqual(null, try parse(a, (try matrix.parseJson(a, bad)).value, "x", "Room"));
}

test "emojis with one name stay apart, and one picture in two packs is one emoji" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first: Image = .{ .shortcode = "cat", .url = "mxc://x.test/1", .body = "cat" };
    const second: Image = .{ .shortcode = "cat", .url = "mxc://x.test/2", .body = "cat" };
    const packs: []const []const Pack = &.{ &.{.{ .id = "a", .name = null, .images = &.{first} }}, &.{.{ .id = "b", .name = null, .images = &.{ second, first } }} };
    const all = try emojis(a, packs);
    try std.testing.expectEqual(2, all.len);
    try std.testing.expectEqualStrings("cat", try typedName(a, packs, first));
    const typed = try typedName(a, packs, second);
    try std.testing.expect(std.mem.startsWith(u8, typed, "cat~"));
    const html = (try Markdown.author(a, try std.fmt.allocPrint(a, ":cat: :{s}:", .{typed}), all, true)).?;
    try std.testing.expectEqualStrings("<img data-mx-emoticon src=\"mxc://x.test/1\" alt=\":cat:\" title=\":cat:\" height=\"32\"> " ++
        "<img data-mx-emoticon src=\"mxc://x.test/2\" alt=\":cat:\" title=\":cat:\" height=\"32\">", html);
}

test "everywhere keeps an owned room_name for unnamed global room packs" {
    var store: matrix.SyncStore = .init(std.testing.allocator);
    defer store.deinit();
    const batch = try matrix.sync.parseBatch(std.testing.allocator,
        \\{"next_batch":"s1",
        \\"account_data":{"events":[{"type":"m.image_pack.rooms","content":{"rooms":{"!unnamed:x.test":{"":{}}}}}]},
        \\"rooms":{"join":{"!unnamed:x.test":{"state":{"events":[
        \\{"type":"m.room.image_pack","state_key":"","sender":"@a:x.test","content":{"images":{"hi":{"url":"mxc://x.test/hi"}}}}
        \\]}}}}}
    );
    defer batch.deinit();
    var changes = try store.apply(null, &batch.value);
    changes.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const packs = try everywhere(arena.allocator(), &store);
    try std.testing.expectEqual(1, packs.len);
    try std.testing.expectEqual(.global_room, packs[0].scope);
    try std.testing.expectEqualStrings("!unnamed:x.test", packs[0].room_id.?);
    try std.testing.expectEqualStrings("!unnamed:x.test", packs[0].room_name.?);
    try std.testing.expectEqualStrings("!unnamed:x.test", packs[0].name.?);
}
