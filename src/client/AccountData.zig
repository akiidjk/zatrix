//! Changes one content of the account data and keeps what other clients put there.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const Text = []const u8;
const Value = std.json.Value;

pub const Read = union(enum) {
    /// Empty if the server has none. Numbers are text, so that none loses a digit.
    object: std.json.ObjectMap,
    failed: Action.Failure,
};

pub fn read(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, event_type: Text) !Read {
    return switch (try matrix.account_data.get(http, a, session, event_type, .{})) {
        .content => |bytes| parse(a, bytes),
        .not_found => .{ .object = .empty },
        .failed => |reason| .{ .failed = .from(reason, io) },
    };
}

/// Anything but an object is left alone.
pub fn parse(a: std.mem.Allocator, bytes: Text) error{OutOfMemory}!Read {
    const value = std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .{ .kind = .invalid_response } },
    };
    return if (value == .object) .{ .object = value.object } else .{ .failed = .{ .kind = .invalid_response } };
}

pub fn write(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, event_type: Text, content: std.json.ObjectMap) !Action.Outcome {
    return switch (try matrix.account_data.set(http, a, session, event_type, try std.json.Stringify.valueAlloc(a, Value{ .object = content }, .{}), .{})) {
        .done => .done,
        .failed => |reason| .{ .failed = .from(reason, io) },
    };
}
