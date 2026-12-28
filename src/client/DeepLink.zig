//! Links to rooms, messages and people: `matrix:` URIs and `https://matrix.to/#/` addresses. They come
//! from strangers, so every part is checked before anything uses it. A link never joins or creates a
//! room by itself.
const std = @import("std");
const matrix = @import("matrix");
const Markdown = @import("Markdown.zig");
const DeepLink = @This();
const Text = []const u8;

pub const max_len = 2048;
/// More servers do not help to join.
const max_via = 8;

pub const Target = union(enum) {
    /// The ID or the alias of a room.
    room: Text,
    user: Text,
};

target: Target,
/// A message in the room.
event: ?Text = null,
/// Servers to join the room through.
via: []const Text = &.{},
/// What the link suggests to do. The user still decides.
action: ?enum { join, chat } = null,

pub const Error = error{ InvalidLink, OutOfMemory };

const web = "https://matrix.to/#/";
const scheme = "matrix:";

/// Whether the text claims to be such a link. `parse` tells whether it is one.
pub fn isLink(text: Text) bool {
    return std.ascii.startsWithIgnoreCase(text, scheme) or std.ascii.startsWithIgnoreCase(text, web);
}

/// All texts of the result are allocated with `a`, which is an arena.
pub fn parse(a: std.mem.Allocator, text: Text) Error!DeepLink {
    if (text.len > max_len) return error.InvalidLink;
    for (text) |byte| if (byte <= ' ' or byte == '\\' or byte == 0x7f) return error.InvalidLink;
    const is_web = std.ascii.startsWithIgnoreCase(text, web);
    if (!is_web and !std.ascii.startsWithIgnoreCase(text, scheme)) return error.InvalidLink;
    var rest = text[if (is_web) web.len else scheme.len..];
    // The specification reserves the fragment of a URI. An ID has no such character unescaped.
    if (!is_web) rest = rest[0 .. std.mem.findScalar(u8, rest, '#') orelse rest.len];
    const query_at = std.mem.findScalar(u8, rest, '?');
    const path = rest[0 .. query_at orelse rest.len];
    var link: DeepLink = if (is_web) try parseWeb(a, path) else try parseUri(a, path);
    if (query_at) |at| try link.readQuery(a, rest[at + 1 ..]);
    return link;
}

fn parseWeb(a: std.mem.Allocator, path: Text) Error!DeepLink {
    const end = std.mem.findScalar(u8, path, '/');
    const id = try decode(a, path[0 .. end orelse path.len]);
    if (id.len == 0) return error.InvalidLink;
    const target: Target = switch (id[0]) {
        '!', '#' => .{ .room = id },
        '@' => .{ .user = id },
        else => return error.InvalidLink,
    };
    // The IDs of messages can have slashes, and not every client escapes them.
    return checked(target, if (end) |at| try decode(a, path[at + 1 ..]) else null);
}

fn parseUri(a: std.mem.Allocator, path: Text) Error!DeepLink {
    var parts = std.mem.splitScalar(u8, path, '/');
    const kind = parts.first();
    const id = parts.next() orelse return error.InvalidLink;
    const target: Target = if (std.mem.eql(u8, kind, "roomid"))
        .{ .room = try withSigil(a, '!', id) }
    else if (std.mem.eql(u8, kind, "r"))
        .{ .room = try withSigil(a, '#', id) }
    else if (std.mem.eql(u8, kind, "u"))
        .{ .user = try withSigil(a, '@', id) }
    else
        return error.InvalidLink;
    var event: ?Text = null;
    if (parts.next()) |next| {
        if (!std.mem.eql(u8, next, "e")) return error.InvalidLink;
        event = try withSigil(a, '$', parts.next() orelse return error.InvalidLink);
    }
    if (parts.next() != null) return error.InvalidLink;
    return checked(target, event);
}

fn checked(target: Target, event: ?Text) error{InvalidLink}!DeepLink {
    switch (target) {
        .room => |id| if (id[0] == '!') {
            _ = matrix.RoomId.parse(id) catch return error.InvalidLink;
        } else {
            const alias = matrix.RoomAlias.parse(id) catch return error.InvalidLink;
            if (alias.localpart.len == 0) return error.InvalidLink;
        },
        .user => |id| {
            _ = matrix.UserId.parse(id) catch return error.InvalidLink;
            if (event != null) return error.InvalidLink;
        },
    }
    if (event) |id| _ = matrix.EventId.parse(id) catch return error.InvalidLink;
    return .{ .target = target, .event = event };
}

fn readQuery(self: *DeepLink, a: std.mem.Allocator, query: Text) Error!void {
    var via: std.ArrayList(Text) = .empty;
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |part| {
        const at = std.mem.findScalar(u8, part, '=') orelse part.len;
        const value = try decode(a, part[@min(at + 1, part.len)..]);
        const key = part[0..at];
        if (std.mem.eql(u8, key, "via")) {
            _ = matrix.ServerName.parse(value) catch return error.InvalidLink;
            if (via.items.len < max_via) try via.append(a, value);
        } else if (std.mem.eql(u8, key, "action")) {
            // Others may come with a later specification.
            self.action = if (std.mem.eql(u8, value, "join")) .join else if (std.mem.eql(u8, value, "chat")) .chat else self.action;
        }
    }
    self.via = via.items;
}

fn withSigil(a: std.mem.Allocator, sigil: u8, part: Text) Error!Text {
    return std.mem.concat(a, u8, &.{ &.{sigil}, try decode(a, part) });
}

/// One part without its percent encoding. Refuses what could hide something, or change the path of a request.
fn decode(a: std.mem.Allocator, part: Text) Error!Text {
    const out = try a.alloc(u8, part.len);
    var len: usize = 0;
    var at: usize = 0;
    while (at < part.len) : (len += 1) {
        out[len] = part[at];
        at += 1;
        if (part[at - 1] != '%') continue;
        if (part.len - at < 2) return error.InvalidLink;
        const high = std.fmt.charToDigit(part[at], 16) catch return error.InvalidLink;
        const low = std.fmt.charToDigit(part[at + 1], 16) catch return error.InvalidLink;
        out[len] = high * 16 + low;
        at += 2;
    }
    const text = out[0..len];
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidLink;
    for (text, 0..) |byte, index| if (byte <= ' ' or byte == 0x7f or byte == '\\' or Markdown.hidden(text[index..])) return error.InvalidLink;
    var names = std.mem.splitScalar(u8, text, '/');
    while (names.next()) |name| {
        const without = std.mem.trimStart(u8, name, "!#$@");
        if (std.mem.eql(u8, without, ".") or std.mem.eql(u8, without, "..")) return error.InvalidLink;
    }
    return text;
}

/// Room for one link that waits, as until the first sync. It is only in memory, and a new one replaces it.
pub const Pending = struct {
    // One more byte than a link can have, so that a longer one stays too long.
    buffer: [max_len + 1]u8 = undefined,
    len: usize = 0,

    pub fn hold(self: *Pending, link: Text) void {
        self.clear();
        self.len = @min(link.len, self.buffer.len);
        @memcpy(self.buffer[0..self.len], link[0..self.len]);
    }

    /// Of what the system asks the app to open, the latest link counts. False if there is none.
    pub fn holdLast(self: *Pending, urls: []const Text) bool {
        var found = false;
        for (urls) |url| if (isLink(url)) {
            self.hold(url);
            found = true;
        };
        return found;
    }

    pub fn get(self: *const Pending) ?Text {
        return if (self.len > 0) self.buffer[0..self.len] else null;
    }

    pub fn clear(self: *Pending) void {
        std.crypto.secureZero(u8, self.buffer[0..self.len]);
        self.len = 0;
    }
};
