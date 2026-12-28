//! Shared places (MSC3488) and live shares of a position (MSC3489, MSC3672): what their events say, what
//! the events of a room add up to, and what is sent. The proposals are still open, so this sends their
//! unstable names beside the `m.location` message of the specification, and reads both names.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const Inbox = @import("../Inbox.zig");
const Text = []const u8;
const Value = std.json.Value;
const string = Inbox.string;
const field = Inbox.field;

pub const max_description = 1000;
const share_types = [_]Text{ "org.matrix.msc3672.beacon_info", "org.matrix.msc3489.beacon_info", "m.beacon_info" };
const beacon_types = [_]Text{ "org.matrix.msc3672.beacon", "org.matrix.msc3489.beacon", "m.beacon" };
const scratch = @import("../session.zig").zeroing_gpa;

pub const Point = struct {
    /// Degrees north, from -90 to 90.
    lat: f64,
    /// Degrees east, from -180 to 180.
    lon: f64,
    /// In meters.
    accuracy: ?f64 = null,

    fn init(lat: Text, lon: Text) ?Point {
        const point: Point = .{ .lat = number(lat) orelse return null, .lon = number(lon) orelse return null };
        return if (@abs(point.lat) <= 90 and @abs(point.lon) <= 180) point else null;
    }

    /// With six decimals, which is about 10 cm.
    fn rounded(degrees: f64) f64 {
        // No negative zero.
        return @round(degrees * 1e6) / 1e6 + 0.0;
    }

    /// Like "45.4642, 9.19", which `parsePoint` reads again.
    pub fn coordinates(self: Point, a: std.mem.Allocator) error{OutOfMemory}!Text {
        return std.fmt.allocPrint(a, "{d}, {d}", .{ rounded(self.lat), rounded(self.lon) });
    }

    pub fn uri(self: Point, a: std.mem.Allocator) error{OutOfMemory}!Text {
        const place = try std.fmt.allocPrint(a, "geo:{d},{d}", .{ rounded(self.lat), rounded(self.lon) });
        return if (self.accuracy) |meters| std.fmt.allocPrint(a, "{s};u={d}", .{ place, @round(meters) }) else place;
    }

    pub fn mapUrl(self: Point, a: std.mem.Allocator) error{OutOfMemory}!Text {
        const lat = rounded(self.lat);
        const lon = rounded(self.lon);
        return std.fmt.allocPrint(a, "https://www.openstreetmap.org/?mlat={d}&mlon={d}#map=16/{d}/{d}", .{ lat, lon, lat, lon });
    }
};

/// Digits with a sign and a point. The standard parser also takes names, exponents and underscores.
fn number(text: Text) ?f64 {
    if (text.len == 0 or text.len > 32) return null;
    for (text) |ch| if (!std.ascii.isDigit(ch) and ch != '.' and ch != '-' and ch != '+') return null;
    return std.fmt.parseFloat(f64, text) catch null;
}

/// The place of a `geo:` URI (RFC 5870), or null if it is none on earth.
pub fn parseUri(text: Text) ?Point {
    if (text.len > 256 or !std.ascii.startsWithIgnoreCase(text, "geo:")) return null;
    var parts = std.mem.splitScalar(u8, text["geo:".len..], ';');
    var numbers = std.mem.splitScalar(u8, parts.first(), ',');
    var point = Point.init(numbers.first(), numbers.next() orelse return null) orelse return null;
    if (numbers.next()) |altitude| if (number(altitude) == null or numbers.next() != null) return null;
    while (parts.next()) |part| {
        const split = std.mem.findScalar(u8, part, '=') orelse continue;
        const value = part[split + 1 ..];
        if (std.ascii.eqlIgnoreCase(part[0..split], "crs")) {
            if (!std.ascii.eqlIgnoreCase(value, "wgs84")) return null;
        } else if (std.ascii.eqlIgnoreCase(part[0..split], "u")) {
            if (number(value)) |meters| if (meters >= 0 and meters < 1e8) {
                point.accuracy = meters;
            };
        }
    }
    return point;
}

/// A place and what follows it.
pub const Typed = struct { point: Point, rest: Text };

/// Coordinates as somebody types or copies them, "45.4642, 9.19" or a `geo:` URI, and a text after them.
pub fn parseTyped(text: Text) ?Typed {
    const all = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(all, "geo:")) {
        const end = std.mem.findAny(u8, all, " \t\r\n") orelse all.len;
        return .{ .point = parseUri(all[0..end]) orelse return null, .rest = std.mem.trim(u8, all[end..], " \t\r\n") };
    }
    var words = std.mem.tokenizeAny(u8, all, " ,\t\r\n");
    const lat = words.next() orelse return null;
    const lon = words.next() orelse return null;
    const point = Point.init(lat, lon) orelse return null;
    const rest = std.mem.trim(u8, words.rest(), " \t\r\n");
    // With decimal commas, "45,46 9,19" is no place at 45, 46.
    if (rest.len > 0 and std.ascii.isDigit(rest[0])) return null;
    return .{ .point = point, .rest = rest };
}

pub fn parsePoint(text: Text) ?Point {
    const typed = parseTyped(text) orelse return null;
    return if (typed.rest.len == 0) typed.point else null;
}

/// What is at the place. The proposal says that a missing one is the sender.
pub const Asset = enum {
    self,
    pin,
    other,

    fn name(self: Asset) Text {
        return if (self == .pin) "m.pin" else "m.self";
    }
};

pub const Location = struct {
    /// Null for a live share without a position yet.
    point: ?Point,
    description: ?Text = null,
    asset: Asset = .self,
    /// When the sender was there.
    ts: ?i64 = null,
    live: ?Live = null,

    pub const Live = struct {
        until: i64,
        /// The sender stopped it, or shares again since.
        ended: bool = false,
    };

    pub fn isLive(self: Location, now: i64) bool {
        const live = self.live orelse return false;
        return !live.ended and now < live.until;
    }
};

/// The content of an `m.location` message or event, or null if it names no place. The strings live in `a`.
pub fn parse(a: std.mem.Allocator, content: Value) error{OutOfMemory}!?Location {
    const about = either(content, "location");
    const uri = if (about) |value| string(value, "uri") else null;
    const point = parseUri(uri orelse string(content, "geo_uri") orelse return null) orelse return null;
    return .{
        .point = point,
        .description = if (about) |value| try described(a, value) else null,
        .asset = assetOf(content),
        .ts = integer(either(content, "ts")),
    };
}

/// Whether an event of this type is a place itself, not a message about one.
pub fn isType(kind: Text) bool {
    return std.mem.eql(u8, kind, "m.location") or std.mem.eql(u8, kind, "org.matrix.msc3488.location");
}

pub fn isShare(kind: Text) bool {
    return contains(&share_types, kind);
}

fn contains(names: []const Text, name: Text) bool {
    for (names) |other| if (std.mem.eql(u8, other, name)) return true;
    return false;
}

fn either(content: Value, comptime name: Text) ?Value {
    return field(content, "m." ++ name) orelse field(content, "org.matrix.msc3488." ++ name);
}

fn integer(value: ?Value) ?i64 {
    const present = value orelse return null;
    return if (present == .number_string) std.fmt.parseInt(i64, present.number_string, 10) catch null else null;
}

fn described(a: std.mem.Allocator, value: Value) error{OutOfMemory}!?Text {
    const text = std.mem.trim(u8, string(value, "description") orelse return null, " \t\r\n");
    return if (text.len > 0) try a.dupe(u8, text) else null;
}

fn assetOf(content: Value) Asset {
    const name = string(either(content, "asset") orelse return .self, "type") orelse return .self;
    return if (std.mem.eql(u8, name, "m.self")) .self else if (std.mem.eql(u8, name, "m.pin")) .pin else .other;
}

/// Null for a share that is stopped, or whose content is none.
fn untilOf(content: Value, sent: i64) ?i64 {
    const live = field(content, "live") orelse return null;
    if (live != .bool or !live.bool) return null;
    const timeout = integer(field(content, "timeout")) orelse return null;
    // One from the future would never end.
    return @min(integer(either(content, "ts")) orelse sent, sent) +| @max(0, timeout);
}

/// The live share that the state of the room has for a user.
pub const Share = struct {
    user_id: Text,
    event_id: Text,
    sent: i64,
    /// Null if it is stopped.
    until: ?i64,

    pub fn isLive(self: Share, now: i64) bool {
        return now < self.until orelse return false;
    }
};

/// The last share of each user, stopped or not.
pub fn ofRoom(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) error{OutOfMemory}![]const Share {
    var shares: std.ArrayList(Share) = .empty;
    for (room.state.keys()) |key| {
        if (!isShare(key.event_type)) continue;
        const raw = room.stateEvent(key.event_type, key.state_key) orelse continue;
        const doc = matrix.parseJson(scratch, raw.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer doc.deinit();
        const event = doc.value;
        if (!std.mem.eql(u8, string(event, "sender") orelse continue, key.state_key)) continue;
        const sent = integer(field(event, "origin_server_ts")) orelse continue;
        try shares.append(a, .{
            .user_id = try a.dupe(u8, key.state_key),
            .event_id = try a.dupe(u8, string(event, "event_id") orelse continue),
            .sent = sent,
            .until = untilOf(field(event, "content") orelse .null, sent),
        });
    }
    return shares.items;
}

/// The events of the timeline that belong to live shares.
pub const Beacons = struct {
    by_share: std.StringHashMapUnmanaged(std.ArrayList(Beacon)) = .empty,
    /// The last share of each user, by its place in the timeline.
    last: std.StringHashMapUnmanaged(usize) = .empty,

    const Beacon = struct { sender: Text, sent: i64, ts: i64, order: usize, point: Point };

    /// `event` is decrypted, and a later one has a higher `order`. Skips what belongs to no share.
    pub fn add(self: *Beacons, a: std.mem.Allocator, event: Value, order: usize, redacted: bool) error{OutOfMemory}!void {
        const kind = string(event, "type") orelse return;
        const sender = string(event, "sender") orelse return;
        if (isShare(kind)) {
            // Also a deleted one took the place of the one before.
            if (!std.mem.eql(u8, string(event, "state_key") orelse return, sender)) return;
            const slot = try self.last.getOrPutValue(a, sender, order);
            slot.value_ptr.* = @max(slot.value_ptr.*, order);
            return;
        }
        if (redacted or !contains(&beacon_types, kind)) return;
        const content = field(event, "content") orelse return;
        const related = field(content, "m.relates_to") orelse return;
        if (!std.mem.eql(u8, string(related, "rel_type") orelse return, "m.reference")) return;
        const share = string(related, "event_id") orelse return;
        const sent = integer(field(event, "origin_server_ts")) orelse return;
        const point = parseUri(string(either(content, "location") orelse return, "uri") orelse return) orelse return;
        const slot = try self.by_share.getOrPutValue(a, share, .empty);
        try slot.value_ptr.append(a, .{ .sender = sender, .sent = sent, .ts = @min(integer(either(content, "ts")) orelse sent, sent), .order = order, .point = point });
    }

    /// The share that the event at `order` started, with its last position. Null if it started none.
    /// `shares` is the state of the room, which also knows what a gap in the timeline hides.
    pub fn location(self: *const Beacons, a: std.mem.Allocator, event: Value, event_id: Text, order: usize, shares: []const Share) error{OutOfMemory}!?Location {
        const sender = string(event, "sender") orelse return null;
        if (!std.mem.eql(u8, string(event, "state_key") orelse return null, sender)) return null;
        const content = field(event, "content") orelse return null;
        const sent = integer(field(event, "origin_server_ts")) orelse return null;
        const until = untilOf(content, sent) orelse return null;
        var best: ?Beacon = null;
        if (self.by_share.get(event_id)) |list| for (list.items) |beacon| {
            if (!std.mem.eql(u8, beacon.sender, sender) or beacon.sent > until) continue;
            if (best) |old| if (beacon.ts < old.ts or (beacon.ts == old.ts and beacon.order < old.order)) continue;
            best = beacon;
        };
        const ended = (self.last.get(sender) orelse order) > order or for (shares) |share| {
            if (std.mem.eql(u8, share.user_id, sender) and !std.mem.eql(u8, share.event_id, event_id) and share.sent > sent) break true;
        } else false;
        return .{
            .point = if (best) |beacon| beacon.point else null,
            .description = try described(a, content),
            .asset = assetOf(content),
            .ts = if (best) |beacon| beacon.ts else null,
            .live = .{ .until = until, .ended = ended },
        };
    }
};

/// A place to send. `ts` is in milliseconds.
pub const Draft = struct { point: Point, description: ?Text = null, asset: Asset = .pin, ts: i64 };
/// A position of the live share that the event started.
pub const Position = struct { share: Text, point: Point, ts: i64 };

pub const Start = struct {
    room_id: Text,
    timeout_ms: i64,
    point: Point,
    ts: i64,
    /// Of the first position.
    transaction_id: [32]u8,
    /// The event that started it. Set by the worker, so that a second try does not start another one.
    share: ?Text = null,
};

pub const position_type = beacon_types[0];

/// For clients that show no places.
pub fn fallback(a: std.mem.Allocator, draft: Draft) error{OutOfMemory}!Text {
    const uri = try draft.point.uri(a);
    return if (draft.description) |text| std.fmt.allocPrint(a, "{s} ({s})", .{ text, uri }) else std.fmt.allocPrint(a, "Location: {s}", .{uri});
}

pub fn json(a: std.mem.Allocator, draft: Draft) error{OutOfMemory}![]u8 {
    const body = try fallback(a, draft);
    const uri = try draft.point.uri(a);
    return stringify(a, .{
        .msgtype = "m.location",
        .body = body,
        .geo_uri = uri,
        .@"m.mentions" = struct {}{},
        .@"org.matrix.msc3488.location" = .{ .uri = uri, .description = draft.description },
        .@"org.matrix.msc3488.asset" = .{ .type = draft.asset.name() },
        .@"org.matrix.msc3488.ts" = draft.ts,
        .@"org.matrix.msc1767.text" = body,
    });
}

pub fn positionJson(a: std.mem.Allocator, position: Position) error{OutOfMemory}![]u8 {
    return stringify(a, .{
        .@"m.relates_to" = .{ .rel_type = "m.reference", .event_id = position.share },
        .@"org.matrix.msc3488.location" = .{ .uri = try position.point.uri(a) },
        .@"org.matrix.msc3488.ts" = position.ts,
    });
}

fn stringify(a: std.mem.Allocator, value: anytype) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

/// Starts a share, unless an earlier try did. State events are never encrypted, so this one has no
/// position. Null if it is started.
pub fn start(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, request: *Start) !?Action.Outcome {
    if (request.share != null) return null;
    const content = try stringify(a, .{
        .live = true,
        .timeout = request.timeout_ms,
        .@"org.matrix.msc3488.ts" = request.ts,
        .@"org.matrix.msc3488.asset" = .{ .type = "m.self" },
    });
    switch (try matrix.rooms.putState(http, a, session, .{ .room_id = request.room_id, .event_type = share_types[0], .state_key = session.user_id, .content = content }, .{})) {
        .sent => |sent| request.share = sent.event_id,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    }
    return null;
}

/// Ends every live share of the user in the room, also one that another client started.
pub fn stop(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, rooms: *const matrix.SyncStore, room_id: Text) !Action.Outcome {
    const room = rooms.rooms.getPtr(room_id) orelse return .{ .failed = .{ .kind = .invalid_request } };
    for (share_types) |event_type| {
        const raw = room.stateEvent(event_type, session.user_id) orelse continue;
        const doc = try matrix.parseJson(a, raw.bytes);
        var content = field(doc.value, "content") orelse continue;
        const live = field(content, "live") orelse continue;
        if (live != .bool or !live.bool) continue;
        try content.object.put(a, "live", .{ .bool = false });
        switch (try matrix.rooms.putState(http, a, session, .{ .room_id = room_id, .event_type = event_type, .state_key = session.user_id, .content = try stringify(a, content) }, .{})) {
            .sent => {},
            .failed => |reason| return .{ .failed = .from(reason, io) },
        }
    }
    return .done;
}

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a geo URI gives a place on earth with its accuracy, or nothing" {
    try expectEqual(Point{ .lat = 45.4642, .lon = 9.19 }, parseUri("geo:45.4642,9.19").?);
    try expectEqual(Point{ .lat = -33.9, .lon = 151.2, .accuracy = 35 }, parseUri("GEO:-33.9,151.2,12;crs=WGS84;U=35;z=3").?);
    try expectEqual(null, parseUri("geo:1,2;u=-4").?.accuracy);
    for ([_]Text{
        "",             "geo:",      "geo:1",     "geo:91,0",    "geo:0,180.1",       "geo:nan,0",       "geo:inf,1", "geo:0x1,2",
        "geo:1e1,2",    "geo:1_0,2", "geo:1,2,x", "geo:1,2,3,4", "geo:1,2;crs=other", "https://x.test/", "geo: 1,2",  "geo:1,2 ",
        "geo:1.2.3,42", "geo:--1,2", "geo:,",     "geo:1,",
    }) |text| try expectEqual(null, parseUri(text));
}

test "typed coordinates have a text after them, and decimal commas are no other place" {
    const typed = parseTyped(" 45.4642,9.19  At the cathedral ").?;
    try expectEqual(Point{ .lat = 45.4642, .lon = 9.19 }, typed.point);
    try expectEqualStrings("At the cathedral", typed.rest);
    try expectEqualStrings("there", parseTyped("geo:1,2;u=3 there").?.rest);
    try expectEqual(Point{ .lat = 45.4642, .lon = -9.19 }, parsePoint("45.4642 -9.19").?);
    for ([_]Text{ "", "45", "45,46 9,19", "north, east", "95, 9", "1, 2 there" }) |text| try expectEqual(null, parsePoint(text));
}

test "a place is written with six decimals, and read again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const point: Point = .{ .lat = 45.46420349, .lon = -0.00000001, .accuracy = 12.4 };
    try expectEqualStrings("45.464203, 0", try point.coordinates(a));
    try expectEqualStrings("geo:45.464203,0;u=12", try point.uri(a));
    try expectEqualStrings("https://www.openstreetmap.org/?mlat=45.464203&mlon=0#map=16/45.464203/0", try point.mapUrl(a));
    try expectEqual(45.464203, parsePoint(try point.coordinates(a)).?.lat);
}

fn parsed(a: std.mem.Allocator, text: Text) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{ .parse_numbers = false });
}

test "a location is read by its stable and unstable names, and from a client that has neither" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at: Point = .{ .lat = 1, .lon = 2 };
    inline for (.{ "m.", "org.matrix.msc3488." }) |prefix| {
        const content = "{\"geo_uri\":\"geo:8,9\",\"" ++ prefix ++ "location\":{\"uri\":\"geo:1,2\",\"description\":\" Home \"},\"" ++ prefix ++ "asset\":{\"type\":\"m.pin\"},\"" ++ prefix ++ "ts\":1234}";
        try std.testing.expectEqualDeep(Location{ .point = at, .description = "Home", .asset = .pin, .ts = 1234 }, (try parse(a, try parsed(a, content))).?);
    }
    try std.testing.expectEqualDeep(Location{ .point = at }, (try parse(a, try parsed(a, "{\"geo_uri\":\"geo:1,2\"}"))).?);
    try expectEqual(.other, (try parse(a, try parsed(a, "{\"geo_uri\":\"geo:1,2\",\"m.asset\":{\"type\":\"x.car\"}}"))).?.asset);
    for ([_]Text{ "{}", "[]", "{\"geo_uri\":7}", "{\"geo_uri\":\"geo:x\"}", "{\"m.location\":[],\"geo_uri\":\"\"}" }) |text| {
        try expectEqual(null, try parse(a, try parsed(a, text)));
    }
}

test "what is sent is a location for every client, and reads back as the same place" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sent = try json(a, .{ .point = .{ .lat = 1.5, .lon = 2 }, .description = "Home", .ts = 5 });
    try expectEqualStrings("{\"msgtype\":\"m.location\",\"body\":\"Home (geo:1.5,2)\",\"geo_uri\":\"geo:1.5,2\",\"m.mentions\":{}," ++
        "\"org.matrix.msc3488.location\":{\"uri\":\"geo:1.5,2\",\"description\":\"Home\"},\"org.matrix.msc3488.asset\":{\"type\":\"m.pin\"}," ++
        "\"org.matrix.msc3488.ts\":5,\"org.matrix.msc1767.text\":\"Home (geo:1.5,2)\"}", sent);
    try std.testing.expectEqualDeep(Location{ .point = .{ .lat = 1.5, .lon = 2 }, .description = "Home", .asset = .pin, .ts = 5 }, (try parse(a, try parsed(a, sent))).?);
}

test "a live share has the last position of its sender, until it is stopped, replaced or over" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bob_starts = "{\"type\":\"org.matrix.msc3672.beacon_info\",\"state_key\":\"@bob:x\",\"sender\":\"@bob:x\",\"origin_server_ts\":100,\"content\":{\"live\":true,\"timeout\":1000,\"org.matrix.msc3488.ts\":90}}";
    const info = try parsed(a, bob_starts);
    const Event = struct { Text, i64, i64, Text };
    var beacons: Beacons = .{};
    try beacons.add(a, info, 1, false);
    try expectEqual(null, (try beacons.location(a, info, "$s", 1, &.{})).?.point);
    for ([_]Event{
        .{ "@bob:x", 200, 200, "geo:1,1" },
        .{ "@bob:x", 300, 300, "geo:2,2" },
        // Late, of somebody else, after the end, and no place.
        .{ "@bob:x", 310, 250, "geo:3,3" },
        .{ "@eve:x", 400, 400, "geo:4,4" },
        .{ "@bob:x", 5000, 5000, "geo:5,5" },
        .{ "@bob:x", 500, 500, "geo:500,5" },
    }, 2..) |event, order| {
        const text = try std.fmt.allocPrint(a, "{{\"type\":\"m.beacon\",\"sender\":\"{s}\",\"origin_server_ts\":{d},\"content\":{{\"m.relates_to\":{{\"rel_type\":\"m.reference\",\"event_id\":\"$s\"}},\"m.location\":{{\"uri\":\"{s}\"}},\"m.ts\":{d}}}}}", .{ event[0], event[1], event[3], event[2] });
        try beacons.add(a, try parsed(a, text), order, false);
    }
    const shared = (try beacons.location(a, info, "$s", 1, &.{})).?;
    try expectEqual(Point{ .lat = 2, .lon = 2 }, shared.point.?);
    try expectEqual(300, shared.ts.?);
    try std.testing.expect(shared.isLive(1089) and !shared.isLive(1090));

    // The state of the room tells what the timeline does not have.
    const stopped: Share = .{ .user_id = "@bob:x", .event_id = "$other", .sent = 600, .until = null };
    try std.testing.expect(!(try beacons.location(a, info, "$s", 1, &.{stopped})).?.isLive(500));
    var older = stopped;
    older.sent = 50;
    try std.testing.expect((try beacons.location(a, info, "$s", 1, &.{older})).?.isLive(500));
    // Deleted or not, the next one took its place.
    try beacons.add(a, try parsed(a, "{\"type\":\"m.beacon_info\",\"state_key\":\"@bob:x\",\"sender\":\"@bob:x\",\"origin_server_ts\":700,\"content\":{}}"), 20, true);
    try std.testing.expect(!(try beacons.location(a, info, "$s", 1, &.{})).?.isLive(500));
}

test "a share of somebody else, a stopped one and one from the future are not live" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const beacons: Beacons = .{};
    for ([_]Text{
        "{\"state_key\":\"@bob:x\",\"sender\":\"@eve:x\",\"origin_server_ts\":1,\"content\":{\"live\":true,\"timeout\":9}}",
        "{\"sender\":\"@bob:x\",\"origin_server_ts\":1,\"content\":{\"live\":true,\"timeout\":9}}",
        "{\"state_key\":\"@bob:x\",\"sender\":\"@bob:x\",\"origin_server_ts\":1,\"content\":{\"live\":false,\"timeout\":9}}",
        "{\"state_key\":\"@bob:x\",\"sender\":\"@bob:x\",\"origin_server_ts\":1,\"content\":{\"live\":true}}",
        "{\"state_key\":\"@bob:x\",\"sender\":\"@bob:x\",\"origin_server_ts\":1,\"content\":[]}",
    }) |text| try expectEqual(null, try beacons.location(a, try parsed(a, text), "$s", 1, &.{}));
    const early = (try beacons.location(a, try parsed(a, "{\"state_key\":\"@bob:x\",\"sender\":\"@bob:x\",\"origin_server_ts\":10,\"content\":{\"live\":true,\"timeout\":9,\"m.ts\":9000}}"), "$s", 1, &.{})).?;
    try expectEqual(19, early.live.?.until);
    const endless = (try beacons.location(a, try parsed(a, "{\"state_key\":\"@bob:x\",\"sender\":\"@bob:x\",\"origin_server_ts\":10,\"content\":{\"live\":true,\"timeout\":9223372036854775807}}"), "$s", 1, &.{})).?;
    try expectEqual(std.math.maxInt(i64), endless.live.?.until);
}
