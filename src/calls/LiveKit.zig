//! The few messages of the LiveKit protocol that a call in a room needs, in the wire format of protocol
//! buffers (`livekit_rtc.proto` and `livekit_models.proto`). Everything else that a server sends is skipped.
//!
//! What is read borrows the message. A server is not trusted to send whole messages, or short ones.
const std = @import("std");
const Text = []const u8;

/// Of the signaling that this was written for. A server leaves out what is newer.
pub const protocol_version = 15;

pub const Error = error{InvalidMessage};

pub const Field = struct {
    number: u32,
    value: union(enum) { number: u64, bytes: Text, float: f32 },

    pub fn text(self: Field) Text {
        return if (self.value == .bytes) self.value.bytes else "";
    }

    pub fn int(self: Field) u64 {
        return if (self.value == .number) self.value.number else 0;
    }

    pub fn has(self: Field) bool {
        return self.int() != 0;
    }
};

/// The fields of one message, in the order of the sender.
pub const Reader = struct {
    rest: Text,

    pub fn next(self: *Reader) Error!?Field {
        if (self.rest.len == 0) return null;
        const key = try self.varint();
        const number = std.math.cast(u32, key >> 3) orelse return error.InvalidMessage;
        if (number == 0) return error.InvalidMessage;
        return .{ .number = number, .value = switch (key & 7) {
            0 => .{ .number = try self.varint() },
            1 => .{ .bytes = try self.take(8) },
            2 => .{ .bytes = try self.take(try self.varint()) },
            5 => .{ .float = @bitCast(std.mem.readInt(u32, (try self.take(4))[0..4], .little)) },
            else => return error.InvalidMessage,
        } };
    }

    fn take(self: *Reader, len: u64) Error!Text {
        if (len > self.rest.len) return error.InvalidMessage;
        defer self.rest = self.rest[@intCast(len)..];
        return self.rest[0..@intCast(len)];
    }

    fn varint(self: *Reader) Error!u64 {
        var value: u64 = 0;
        for (0..10) |index| {
            const byte = (try self.take(1))[0];
            value |= std.math.shl(u64, byte & 0x7f, index * 7);
            if (byte < 0x80) return value;
        }
        return error.InvalidMessage;
    }
};

pub fn read(bytes: Text) Reader {
    return .{ .rest = bytes };
}

/// `SignalResponse`, by the numbers of its fields.
pub const Response = union(enum) {
    join: Text,
    answer: Text,
    offer: Text,
    trickle: Trickle,
    update: Text,
    published: Published,
    leave,
    speakers: Text,
    pong,
    other,

    pub const Trickle = struct { is_publisher: bool = true, candidate: Text = "" };
    pub const Published = struct { cid: Text = "", sid: Text = "" };

    pub fn parse(bytes: Text) Error!Response {
        var reader = read(bytes);
        while (try reader.next()) |field| switch (field.number) {
            1 => return .{ .join = field.text() },
            2 => return .{ .answer = try textIn(field.text(), 2) },
            3 => return .{ .offer = try textIn(field.text(), 2) },
            4 => {
                var trickle: Trickle = .{};
                var parts = read(field.text());
                while (try parts.next()) |part| switch (part.number) {
                    1 => trickle.candidate = part.text(),
                    2 => trickle.is_publisher = !part.has(),
                    else => {},
                };
                return .{ .trickle = trickle };
            },
            5 => return .{ .update = field.text() },
            6 => {
                var published: Published = .{};
                var parts = read(field.text());
                while (try parts.next()) |part| switch (part.number) {
                    1 => published.cid = part.text(),
                    2 => published.sid = (try Track.parse(part.text())).sid,
                    else => {},
                };
                return .{ .published = published };
            },
            8 => return .leave,
            10 => return .{ .speakers = field.text() },
            18, 20 => return .pong,
            else => {},
        };
        return .other;
    }
};

/// The last description with this number. C would only see the part before a zero.
fn textIn(bytes: Text, number: u32) Error!Text {
    var found: Text = "";
    var reader = read(bytes);
    while (try reader.next()) |field| {
        if (field.number == number) found = field.text();
    }
    if (std.mem.findScalar(u8, found, 0) != null) return error.InvalidMessage;
    return found;
}

pub const Source = enum(u8) { unknown, camera, microphone, screen, screen_sound, _ };

pub const Track = struct {
    sid: Text = "",
    source: Source = .unknown,
    is_muted: bool = false,

    pub fn parse(bytes: Text) Error!Track {
        var track: Track = .{};
        var reader = read(bytes);
        while (try reader.next()) |field| switch (field.number) {
            1 => track.sid = field.text(),
            4 => track.is_muted = field.has(),
            9 => track.source = @fromBackingInt(std.math.cast(u8, field.int()) orelse 0),
            else => {},
        };
        return track;
    }
};

pub const Participant = struct {
    sid: Text = "",
    identity: Text = "",
    is_gone: bool = false,
    /// For `tracks`.
    bytes: Text,

    pub fn parse(bytes: Text) Error!Participant {
        var participant: Participant = .{ .bytes = bytes };
        var reader = read(bytes);
        while (try reader.next()) |field| switch (field.number) {
            1 => participant.sid = field.text(),
            2 => participant.identity = field.text(),
            3 => participant.is_gone = field.int() == 3,
            // Whoever reads them later meets no damaged one.
            4 => _ = try Track.parse(field.text()),
            else => {},
        };
        return participant;
    }

    /// The last track of this source that was published.
    pub fn track(self: Participant, source: Source) ?Track {
        var found: ?Track = null;
        var reader = read(self.bytes);
        while (reader.next() catch unreachable) |field| {
            if (field.number != 4) continue;
            const candidate = Track.parse(field.text()) catch unreachable;
            if (candidate.source == source and candidate.sid.len > 0) found = candidate;
        }
        return found;
    }
};

pub const Speaker = struct {
    sid: Text = "",
    /// From 0 to 100.
    level: u8 = 0,

    pub fn parse(bytes: Text) Error!Speaker {
        var speaker: Speaker = .{};
        var is_active = false;
        var reader = read(bytes);
        while (try reader.next()) |field| switch (field.number) {
            1 => speaker.sid = field.text(),
            2 => if (field.value == .float and field.value.float > 0) {
                speaker.level = @trunc(@min(field.value.float, 1) * 100);
            },
            3 => is_active = field.has(),
            else => {},
        };
        // A quiet voice is one too.
        speaker.level = if (is_active) @max(speaker.level, 1) else 0;
        return speaker;
    }
};

/// Writes one `SignalRequest`. Lengths come before what they measure, so each message is made from the inside.
pub const Writer = struct {
    out: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    pub fn deinit(self: *Writer) void {
        std.crypto.secureZero(u8, self.out.items);
        self.out.deinit(self.gpa);
    }

    fn varint(self: *Writer, value: u64) !void {
        var rest = value;
        while (rest >= 0x80) : (rest >>= 7) try self.out.append(self.gpa, @as(u8, @truncate(rest)) | 0x80);
        try self.out.append(self.gpa, @intCast(rest));
    }

    pub fn int(self: *Writer, field: u32, value: u64) !void {
        if (value == 0) return;
        try self.varint(@as(u64, field) << 3);
        try self.varint(value);
    }

    pub fn bytes(self: *Writer, field: u32, value: Text) !void {
        try self.varint(@as(u64, field) << 3 | 2);
        try self.varint(value.len);
        try self.out.appendSlice(self.gpa, value);
    }
};

pub const Request = union(enum) {
    offer: Text,
    answer: Text,
    trickle: Response.Trickle,
    add_track: struct { cid: Text, source: Source, is_muted: bool, width: u32 = 0, height: u32 = 0 },
    mute: struct { sid: Text, is_muted: bool },
    subscribe: struct { sid: Text, wanted: bool },
    quality: struct { sid: Text, quality: Quality },
    leave,
    /// The time in milliseconds.
    ping: u64,

    /// The caller frees it.
    pub fn encodeAlloc(self: Request, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var inner: Writer = .{ .gpa = gpa };
        defer inner.deinit();
        const field: u32 = switch (self) {
            .offer, .answer => |sdp| field: {
                try inner.bytes(1, @tagName(self));
                try inner.bytes(2, sdp);
                break :field if (self == .offer) 1 else 2;
            },
            .trickle => |trickle| field: {
                try inner.bytes(1, trickle.candidate);
                try inner.int(2, @intFromBool(!trickle.is_publisher));
                break :field 3;
            },
            .add_track => |track| field: {
                try inner.bytes(1, track.cid);
                try inner.bytes(2, @tagName(track.source));
                try inner.int(3, @intFromBool(track.source != .microphone));
                try inner.int(4, track.width);
                try inner.int(5, track.height);
                try inner.int(6, @intFromBool(track.is_muted));
                try inner.int(8, @backingInt(track.source));
                // The second copy of each packet that some clients send is not made here.
                try inner.int(13, 1);
                break :field 4;
            },
            .mute => |mute| field: {
                try inner.bytes(1, mute.sid);
                try inner.int(2, @intFromBool(mute.is_muted));
                break :field 5;
            },
            .subscribe => |subscribe| field: {
                try inner.bytes(1, subscribe.sid);
                try inner.int(2, @intFromBool(subscribe.wanted));
                break :field 6;
            },
            .quality => |setting| field: {
                try inner.bytes(1, setting.sid);
                try inner.int(4, @backingInt(setting.quality));
                break :field 7;
            },
            .leave => field: {
                const client_initiated = 1;
                try inner.int(2, client_initiated);
                break :field 8;
            },
            .ping => |time| field: {
                try inner.int(1, time);
                break :field 16;
            },
        };
        var outer: Writer = .{ .gpa = gpa };
        errdefer outer.deinit();
        try outer.bytes(field, inner.out.items);
        return outer.out.toOwnedSlice(gpa);
    }
};

pub const Quality = enum(u8) { low, medium, high };

const testing = std.testing;

test "requests have the bytes of the protocol" {
    for ([_]struct { Request, Text }{
        .{ .{ .offer = "v=0" }, "\x0a\x0c\x0a\x05offer\x12\x03v=0" },
        .{ .{ .answer = "v=0" }, "\x12\x0d\x0a\x06answer\x12\x03v=0" },
        .{ .{ .trickle = .{ .is_publisher = false, .candidate = "{}" } }, "\x1a\x06\x0a\x02{}\x10\x01" },
        .{ .{ .add_track = .{ .cid = "c", .source = .microphone, .is_muted = true } }, "\x22\x15\x0a\x01c\x12\x0amicrophone\x30\x01\x40\x02\x68\x01" },
        .{ .{ .mute = .{ .sid = "TR", .is_muted = true } }, "\x2a\x06\x0a\x02TR\x10\x01" },
        .{ .{ .subscribe = .{ .sid = "TR", .wanted = false } }, "\x32\x04\x0a\x02TR" },
        .{ .{ .quality = .{ .sid = "TR", .quality = .high } }, "\x3a\x06\x0a\x02TR\x20\x02" },
        .{ .leave, "\x42\x02\x10\x01" },
        .{ .{ .ping = 300 }, "\x82\x01\x03\x08\xac\x02" },
    }) |case| {
        const bytes = try case[0].encodeAlloc(testing.allocator);
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(case[1], bytes);
    }
}

test "participants, tracks and speakers are read, and fields nobody knows are skipped" {
    const update = try Response.parse("\x2a\x21\x0a\x1f\x0a\x02PA\x12\x01a\x18\x02\x22\x0b\x0a\x02TR\x20\x01\x48\x02\x98\x06\x07\x22\x07\x0a\x03TR2\x48\x01");
    var list = read(update.update);
    const participant: Participant = try .parse((try list.next()).?.text());
    try testing.expectEqualStrings("PA", participant.sid);
    try testing.expectEqualStrings("a", participant.identity);
    try testing.expect(!participant.is_gone);
    try testing.expectEqualDeep(Track{ .sid = "TR", .source = .microphone, .is_muted = true }, participant.track(.microphone).?);
    try testing.expectEqualStrings("TR2", participant.track(.camera).?.sid);
    try testing.expectEqual(null, participant.track(.screen));
    try testing.expect((try Participant.parse("\x18\x03")).is_gone);

    try testing.expectEqual(50, (try Speaker.parse("\x0a\x01a\x15\x00\x00\x00\x3f\x18\x01")).level);
    try testing.expectEqual(0, (try Speaker.parse("\x15\x00\x00\x00\x3f")).level);
    // Not a number, and one that is too large.
    try testing.expectEqual(1, (try Speaker.parse("\x15\x00\x00\xc0\x7f\x18\x01")).level);
    try testing.expectEqual(100, (try Speaker.parse("\x15\x00\x00\x80\x7f\x18\x01")).level);
}

test "damaged messages are refused" {
    for ([_]Text{ "\x2a", "\x2a\x05ab", "\x0b", "\x00\x01", "\x22\x02\x0a\x05", "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", "\x32\x03\x12\x01\x0a" }) |bad| {
        try testing.expectError(error.InvalidMessage, Response.parse(bad));
    }
    try testing.expectError(error.InvalidMessage, Participant.parse("\x22\x02\x0a\x09"));
    try testing.expectEqual(.other, try Response.parse(""));
    var random: std.Random.DefaultPrng = .init(testing.random_seed);
    for (0..2000) |_| {
        var bytes: [64]u8 = undefined;
        random.fill(&bytes);
        const text = bytes[0 .. bytes[0] % 64];
        const participant = Participant.parse(text) catch continue;
        _ = participant.track(.camera);
    }
}
