//! Direct chats: which rooms are one, as `m.direct` of the account says, and how to start one.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const Text = []const u8;
const Value = std.json.Value;

const event_type = "m.direct";
const max_found = 20;
const max_response = 256 * 1024;

pub const Start = struct {
    user_id: Text,
    /// Set in the initial state, so no message can precede it.
    encrypted: bool,
};

/// Someone the homeserver knows. The name is unproven text of a stranger.
pub const Person = struct { user_id: Text, display_name: ?Text = null, avatar_url: ?Text = null };

/// The other user of each direct room. The result lives in the arena `a`.
pub fn rooms(a: std.mem.Allocator, store: *const matrix.SyncStore) error{OutOfMemory}!std.StringHashMapUnmanaged(Text) {
    var found: std.StringHashMapUnmanaged(Text) = .empty;
    const raw = store.account_data.get(.{ .event_type = event_type }) orelse return found;
    const doc = matrix.parseJson(a, raw.bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => found,
    };
    if (doc.value != .object) return found;
    const content = doc.value.object.get("content") orelse return found;
    if (content != .object) return found;
    for (content.object.keys(), content.object.values()) |user, list| {
        _ = matrix.UserId.parseHistorical(user) catch continue;
        if (list != .array) continue;
        for (list.array.items) |id| if (id == .string) {
            const entry = try found.getOrPut(a, id.string);
            if (!entry.found_existing) entry.value_ptr.* = user;
        };
    }
    return found;
}

/// Runs a request about direct chats, or returns null if `request` is another kind.
pub fn run(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, request: Action.Request) !?Action.Outcome {
    switch (request) {
        .start_direct => |r| {
            const room_id = switch (try matrix.rooms.create(http, a, session, .{
                .preset = .trusted_private_chat,
                .is_direct = true,
                .invite = &.{r.user_id},
                .initial_state = if (r.encrypted) &.{matrix.rooms.encryption_state} else &.{},
            }, .{})) {
                .room_id => |id| id,
                .failed => |reason| return .{ .failed = .from(reason, io) },
            };
            try mark(a, http, session, r.user_id, room_id);
            return .{ .room_id = room_id };
        },
        .join_direct => |r| {
            const room_id = switch (try matrix.rooms.join(http, a, session, .{ .room = r.room_id }, .{})) {
                .room_id => |id| id,
                .failed => |reason| return .{ .failed = .from(reason, io) },
            };
            try mark(a, http, session, r.user_id, room_id);
            return .{ .room_id = room_id };
        },
        .search_people => |term| return try search(io, a, http, session, term),
        else => return null,
    }
}

/// Lists the room under `user_id` and keeps the rest of the content. The room is there already, so a
/// failure is none of the action: a repeated one would create a second room.
fn mark(a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, user_id: Text, room_id: Text) !void {
    var root: std.json.ObjectMap = .empty;
    switch (try matrix.account_data.get(http, a, session, event_type, .{})) {
        .content => |bytes| {
            const value = std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false }) catch return;
            if (value != .object) return;
            root = value.object;
        },
        .not_found => {},
        .failed => return,
    }
    const entry = try root.getOrPut(a, user_id);
    if (!entry.found_existing or entry.value_ptr.* != .array) entry.value_ptr.* = .{ .array = .init(a) };
    for (entry.value_ptr.array.items) |id| if (id == .string and std.mem.eql(u8, id.string, room_id)) return;
    try entry.value_ptr.array.append(.{ .string = room_id });
    _ = try matrix.account_data.set(http, a, session, event_type, try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{}), .{});
}

fn search(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, term: Text) !Action.Outcome {
    const url = try std.fmt.allocPrint(a, "{s}/_matrix/client/v3/user_directory/search", .{std.mem.trimEnd(u8, session.base_url, "/")});
    const body = try std.json.Stringify.valueAlloc(a, .{ .search_term = term, .limit = max_found }, .{});
    const response = http.post(a, url, body, .{
        .content_type = matrix.HttpClient.json_content_type,
        .max_body_bytes = max_response,
        .headers = &.{.{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", session.access_token }) }},
        .credential_policy = switch (session.scheme_policy) {
            .https_only => .https_only,
            .allow_loopback_http => .allow_loopback_http,
        },
    }) catch |err| return switch (err) {
        error.Canceled, error.OutOfMemory, error.ConcurrencyUnavailable => err,
        else => .{ .failed = .{ .kind = .network, .retryable = true } },
    };
    if (response.status != 200) {
        var failure: Action.Failure = .fromStatus(response.status, response.retry_after, io);
        // Not worth a sign-out. The sync finds out by itself.
        failure.session_ended = false;
        return .{ .failed = failure };
    }
    return .{ .people = try people(a, response.body) };
}

fn people(a: std.mem.Allocator, body: Text) error{OutOfMemory}![]const Person {
    var found: std.ArrayList(Person) = .empty;
    const value = std.json.parseFromSliceLeaky(Value, a, body, .{ .parse_numbers = false }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => &.{},
    };
    if (value != .object) return &.{};
    const results = value.object.get("results") orelse return &.{};
    if (results != .array) return &.{};
    for (results.array.items) |entry| {
        if (found.items.len == max_found) break;
        if (entry != .object) continue;
        const user_id = text(entry, "user_id") orelse continue;
        _ = matrix.UserId.parseHistorical(user_id) catch continue;
        try found.append(a, .{ .user_id = user_id, .display_name = text(entry, "display_name"), .avatar_url = text(entry, "avatar_url") });
    }
    return found.items;
}

fn text(value: Value, name: Text) ?Text {
    const field = value.object.get(name) orelse return null;
    return if (field == .string and field.string.len > 0) field.string else null;
}

test "people of the directory have a valid ID" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try people(arena.allocator(), "{\"results\":[{\"user_id\":\"@a:b.test\",\"display_name\":\"A\",\"avatar_url\":null},{\"user_id\":\"#a:b.test\"},{\"display_name\":\"nobody\"},7]}");
    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqualStrings("A", found[0].display_name.?);
    for ([_]Text{ "", "[]", "{}", "{\"results\":{}}" }) |broken| try std.testing.expectEqual(0, (try people(arena.allocator(), broken)).len);
}
