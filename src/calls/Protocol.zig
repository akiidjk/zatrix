//! The messages between Zatrix and its media helper, over two pipes. Both sides use this file, but the
//! helper may be of another build, so any change of `MediaEngine.Command`, `Event` or `FrameMailbox` needs a new `version`.
//! The adapter of the helper never sees a message, see `RtcHelperHost.zig`.
//!
//! A message is a header of 8 bytes and its payload. All numbers are little-endian:
//!
//!     u32 payload length, u8 version, u8 kind, u8 tag of the union, u8 zero
//!
//! In a payload a text is a u32 length and its bytes, a list is a u32 count and its items, an optional
//! is a u8 that is 0 or 1 and then the value, an enum and a bool are a u8, and a struct is its fields in
//! order. Nothing here has a place for a Matrix access token.
const std = @import("std");
const MediaEngine = @import("MediaEngine.zig");
const Protocol = @This();

pub const version = 2;
pub const header_len = 8;
/// The largest session description that fits in a Matrix event is smaller.
pub const max_payload = 256 * 1024;
/// In one list.
pub const max_items = 256;

pub const Kind = enum(u8) {
    command = 1,
    event = 2,
    /// The first message of the helper. Has no payload.
    hello = 3,
};

pub const hello = [header_len]u8{ 0, 0, 0, 0, version, @backingInt(Kind.hello), 0, 0 };

pub const Header = struct { len: u32, kind: Kind, tag: u8 };
pub const Error = error{ InvalidMessage, OutOfMemory };

pub fn header(bytes: *const [header_len]u8) error{InvalidMessage}!Header {
    const len = std.mem.readInt(u32, bytes[0..4], .little);
    if (len > max_payload or bytes[4] != version or bytes[7] != 0) return error.InvalidMessage;
    return .{ .len = len, .kind = std.enums.fromInt(Kind, bytes[5]) orelse return error.InvalidMessage, .tag = bytes[6] };
}

/// The caller frees it. It can hold credentials, so use an allocator that wipes.
pub fn encode(gpa: std.mem.Allocator, message: anytype) Error![]u8 {
    const kind: Kind = switch (@TypeOf(message)) {
        MediaEngine.Command => .command,
        MediaEngine.Event => .event,
        else => @compileError("not a message"),
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, header_len);
    switch (message) {
        inline else => |payload| try write(gpa, &out, payload),
    }
    if (out.items.len - header_len > max_payload) return error.InvalidMessage;
    std.mem.writeInt(u32, out.items[0..4], @intCast(out.items.len - header_len), .little);
    out.items[4] = version;
    out.items[5] = @backingInt(kind);
    out.items[6] = @backingInt(std.meta.activeTag(message));
    return out.toOwnedSlice(gpa);
}

/// Copies everything into `arena`.
pub fn decode(comptime T: type, arena: std.mem.Allocator, tag: u8, payload: []const u8) Error!T {
    const Tag = std.meta.Tag(T);
    const active = std.enums.fromInt(Tag, tag) orelse return error.InvalidMessage;
    var rest = payload;
    const message: T = switch (active) {
        inline else => |t| @unionInit(T, @tagName(t), try read(@FieldType(T, @tagName(t)), arena, &rest)),
    };
    return if (rest.len == 0) message else error.InvalidMessage;
}

fn write(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype) Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try out.append(gpa, @intFromBool(value)),
        .int => {
            var bytes: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &bytes, value, .little);
            try out.appendSlice(gpa, &bytes);
        },
        .@"enum" => try out.append(gpa, @intCast(@backingInt(value))),
        .optional => {
            try out.append(gpa, @intFromBool(value != null));
            if (value) |inner| try write(gpa, out, inner);
        },
        .pointer => |pointer| {
            if (value.len > if (pointer.child == u8) max_payload else max_items) return error.InvalidMessage;
            try write(gpa, out, @as(u32, @intCast(value.len)));
            if (pointer.child == u8) try out.appendSlice(gpa, value) else for (value) |item| try write(gpa, out, item);
        },
        .@"struct" => inline for (comptime std.meta.fieldNames(T)) |name| try write(gpa, out, @field(value, name)),
        else => comptime unreachable,
    }
}

fn take(rest: *[]const u8, len: usize) error{InvalidMessage}![]const u8 {
    if (rest.len < len) return error.InvalidMessage;
    defer rest.* = rest.*[len..];
    return rest.*[0..len];
}

fn read(comptime T: type, arena: std.mem.Allocator, rest: *[]const u8) Error!T {
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return switch ((try take(rest, 1))[0]) {
            0 => false,
            1 => true,
            else => error.InvalidMessage,
        },
        .int => return std.mem.readInt(T, (try take(rest, @sizeOf(T)))[0..@sizeOf(T)], .little),
        .@"enum" => return std.enums.fromInt(T, (try take(rest, 1))[0]) orelse error.InvalidMessage,
        .optional => |optional| return if (try read(bool, arena, rest)) try read(optional.child, arena, rest) else null,
        .pointer => |pointer| {
            const len = try read(u32, arena, rest);
            if (pointer.child == u8) {
                const text = try take(rest, len);
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidMessage;
                return arena.dupe(u8, text);
            }
            if (len > max_items) return error.InvalidMessage;
            const items = try arena.alloc(pointer.child, len);
            for (items) |*item| item.* = try read(pointer.child, arena, rest);
            return items;
        },
        .@"struct" => {
            var value: T = undefined;
            inline for (comptime std.meta.fieldNames(T)) |name| @field(value, name) = try read(@FieldType(T, name), arena, rest);
            return value;
        },
        else => comptime unreachable,
    }
}
