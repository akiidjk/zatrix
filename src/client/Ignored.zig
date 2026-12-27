//! The users the account ignores, as `m.ignored_user_list` of its account data says. The server stops
//! sending what they write, and what is on this device already is hidden where it is read.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const Ignored = @This();
const Text = []const u8;
const Value = std.json.Value;

const event_type = "m.ignored_user_list";
const field = "ignored_users";

pub const Change = struct { user_id: Text, ignored: bool };

/// The ignored users, sorted. The result lives in the arena `a`.
pub fn list(a: std.mem.Allocator, store: *const matrix.SyncStore) error{OutOfMemory}![]const Text {
    const raw = store.account_data.get(.{ .event_type = event_type }) orelse return &.{};
    const doc = matrix.parseJson(a, raw.bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => &.{},
    };
    var value = doc.value;
    for ([_]Text{ "content", field }) |name| {
        if (value != .object) return &.{};
        value = value.object.get(name) orelse return &.{};
    }
    if (value != .object) return &.{};
    var users: std.ArrayList(Text) = .empty;
    for (value.object.keys()) |id| {
        _ = matrix.UserId.parseHistorical(id) catch continue;
        try users.append(a, try a.dupe(u8, id));
    }
    std.mem.sort(Text, users.items, {}, struct {
        fn less(_: void, x: Text, y: Text) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return users.items;
}

pub fn has(users: []const Text, user_id: Text) bool {
    for (users) |id| if (std.mem.eql(u8, id, user_id)) return true;
    return false;
}

/// Changes one entry of the list that the server has, so the others stay as they are.
pub fn set(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, change: Change) !Action.Outcome {
    _ = matrix.UserId.parseHistorical(change.user_id) catch return .{ .failed = .{ .kind = .invalid_request } };
    // Nobody could take that back from what they no longer see.
    if (change.ignored and std.mem.eql(u8, change.user_id, session.user_id)) return .{ .failed = .{ .kind = .invalid_request } };
    var root: std.json.ObjectMap = .empty;
    switch (try matrix.account_data.get(http, a, session, event_type, .{})) {
        .content => |bytes| {
            const value = std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => .{ .failed = .{ .kind = .invalid_response } },
            };
            if (value != .object) return .{ .failed = .{ .kind = .invalid_response } };
            root = value.object;
        },
        .not_found => {},
        .failed => |reason| return .{ .failed = .from(reason, io) },
    }
    const users = try root.getOrPut(a, field);
    if (!users.found_existing or users.value_ptr.* != .object) users.value_ptr.* = .{ .object = .empty };
    if (change.ignored == users.value_ptr.object.contains(change.user_id)) return .done;
    if (change.ignored) {
        try users.value_ptr.object.put(a, change.user_id, .{ .object = .empty });
    } else _ = users.value_ptr.object.orderedRemove(change.user_id);
    return switch (try matrix.account_data.set(http, a, session, event_type, try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{}), .{})) {
        .done => .done,
        .failed => |reason| .{ .failed = .from(reason, io) },
    };
}
