//! Room actions and history backfill. Every function sends one request with the caller's session.
const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const Action = @import("Action.zig");
const Text = []const u8;

pub const page_size: u32 = 50;

/// Runs a room request of `action`, or returns null if it is another kind of request.
pub fn run(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    db: *Store,
    request: Action.Request,
) error{ Canceled, ConcurrencyUnavailable, OutOfMemory }!?Action.Outcome {
    const rooms = matrix.rooms;
    switch (request) {
        .create_room => |r| {
            var options = r.options;
            if (r.encrypted) options.initial_state = try std.mem.concat(a, Text, &.{ options.initial_state, &.{rooms.encryption_state} });
            return try convert(io, try rooms.create(http, a, session, options, .{}));
        },
        .join_room => |r| return try convert(io, try rooms.join(http, a, session, r, .{})),
        .leave_room => |r| return try convert(io, try rooms.leave(http, a, session, r.room_id, r.reason, .{})),
        .invite_user => |r| return try convert(io, try rooms.invite(http, a, session, r, .{})),
        .set_typing => |r| return try convert(io, try rooms.setTyping(http, a, session, r, .{})),
        .send_receipt => |r| return try convert(io, try rooms.sendReceipt(http, a, session, r, .{})),
        .set_read_markers => |r| return try convert(io, try rooms.setReadMarkers(http, a, session, r, .{})),
        .upload_filter => |filter| return try convert(io, try rooms.uploadFilter(http, a, session, filter, .{})),
        .backfill_room => |r| return try backfill(io, a, http, session, db, r.room_id),
        .knock_room => |r| return try convert(io, try rooms.knock(http, a, session, r, .{})),
        .space_hierarchy => |r| return try hierarchy(io, a, http, session, .{ .room_id = r.room_id, .from = r.from, .limit = page_size }),
        .public_rooms => |r| return try publicRooms(io, a, http, session, r),
        .own_profile => return switch (try matrix.profile.get(http, a, session, session.user_id, .{})) {
            .profile => |found| .{ .profile = .{ .display_name = found.display_name, .avatar_url = if (found.avatar_url) |uri| uri.bytes else null } },
            .not_found => .{ .profile = .{} },
            .failed => |reason| .{ .failed = .from(reason, io) },
        },
        // Any server knows an empty name as none, and only newer ones can delete.
        .set_display_name => |name| return try convert(io, try matrix.profile.set(http, a, session, .{ .display_name = name }, .{})),
        .remove_avatar => return try convert(io, try matrix.profile.delete(http, a, session, "avatar_url", .{})),
        .set_favourite => |r| return try setFavourite(io, a, http, session, r.room_id, r.on),
        .link_child => |r| {
            const content = if (r.linked)
                try std.json.Stringify.valueAlloc(a, .{ .via = &[_]Text{serverOf(session.user_id)} }, .{})
            else
                // A child without servers is none.
                "{}";
            return switch (try rooms.putState(http, a, session, .{ .room_id = r.space_id, .event_type = "m.space.child", .state_key = r.room_id, .content = content }, .{})) {
                .sent => .done,
                .failed => |reason| .{ .failed = .from(reason, io) },
            };
        },
        else => return null,
    }
}

pub fn serverOf(user_id: Text) Text {
    return user_id[if (std.mem.findScalar(u8, user_id, ':')) |colon| colon + 1 else user_id.len..];
}

const favourite_tag = "m.favourite";

/// Whether the account tagged the room as a favourite.
pub fn isFavourite(gpa: std.mem.Allocator, room: *const matrix.SyncStore.Room) error{OutOfMemory}!bool {
    const raw = room.account_data.get(.{ .event_type = "m.tag" }) orelse return false;
    const doc = matrix.parseJson(gpa, raw.bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer doc.deinit();
    var value = doc.value;
    for ([_]Text{ "content", "tags", favourite_tag }) |name| {
        if (value != .object) return false;
        value = value.object.get(name) orelse return false;
    }
    return true;
}

fn setFavourite(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, room_id: Text, on: bool) error{ Canceled, ConcurrencyUnavailable, OutOfMemory }!Action.Outcome {
    const encoded: std.fmt.Alt(std.Uri.Component, std.Uri.Component.formatEscaped) = .{ .data = .{ .raw = session.user_id } };
    const room: @TypeOf(encoded) = .{ .data = .{ .raw = room_id } };
    const url = try std.fmt.allocPrint(a, "{s}/_matrix/client/v3/user/{f}/rooms/{f}/tags/{s}", .{ std.mem.trimEnd(u8, session.base_url, "/"), encoded, room, favourite_tag });
    const options: matrix.HttpClient.PostOptions = .{
        .content_type = if (on) matrix.HttpClient.json_content_type else null,
        .headers = &.{.{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", session.access_token }) }},
        .credential_policy = switch (session.scheme_policy) {
            .https_only => .https_only,
            .allow_loopback_http => .allow_loopback_http,
        },
    };
    const response = (if (on) http.put(a, url, "{}", options) else http.delete(a, url, options)) catch |err| return switch (err) {
        error.Canceled, error.OutOfMemory, error.ConcurrencyUnavailable => |e| e,
        else => .{ .failed = .{ .kind = .network, .retryable = true } },
    };
    if (response.status == 200) return .done;
    var failure: Action.Failure = .fromStatus(response.status, response.retry_after, io);
    // Not worth a sign-out. The sync finds out by itself.
    failure.session_ended = false;
    return .{ .failed = failure };
}

/// `a` is the arena of the action, so outcomes are kept instead of freed.
fn convert(io: std.Io, outcome: anytype) !Action.Outcome {
    return switch (outcome) {
        .failed => |reason| .{ .failed = .from(reason, io) },
        inline else => |payload, tag| @unionInit(Action.Outcome, @tagName(tag), payload),
    };
}

const max_directory_bytes = 4 * 1024 * 1024;

/// The page stays in the arena `a`, so its strings are not copied.
fn hierarchy(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    request: matrix.spaces.HierarchyRequest,
) error{ Canceled, ConcurrencyUnavailable, OutOfMemory }!Action.Outcome {
    const page = switch (try matrix.spaces.hierarchy(http, a, session, request, .{ .max_body_bytes = max_directory_bytes })) {
        .page => |page| page,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    var found: std.ArrayList(Action.DirectoryRoom) = .empty;
    var links: std.ArrayList(Action.Link) = .empty;
    for (page.rooms) |room| {
        try found.append(a, .{
            .id = room.room_id.bytes,
            .name = room.name,
            .topic = room.topic,
            .alias = if (room.canonical_alias) |alias| alias.bytes else null,
            .members = room.num_joined_members,
            .join_rule = room.join_rule,
            .is_space = room.isSpace(),
            .avatar_url = room.avatar_url,
            .encrypted = room.encryption != null,
        });
        for (room.children) |child| {
            var via: std.ArrayList(Text) = .empty;
            var servers = child.via.iterator();
            while (servers.next()) |server| try via.append(a, server.bytes);
            try links.append(a, .{ .room_id = child.room_id.bytes, .via = via.items });
        }
    }
    return .{ .directory = .{ .rooms = found.items, .links = links.items, .next_batch = page.next_batch } };
}

fn publicRooms(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    request: Action.PublicRooms,
) !Action.Outcome {
    const page = switch (try matrix.directory.publicRooms(http, a, session, .{
        .server = request.server,
        .search_term = request.search_term,
        .since = request.since,
        .limit = page_size,
    }, .{ .max_body_bytes = max_directory_bytes })) {
        .page => |page| page,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    // A room of another server's list is joined through that server.
    const via: []const Text = if (request.server) |server| try a.dupe(Text, &.{server}) else &.{};
    var found: std.ArrayList(Action.DirectoryRoom) = .empty;
    for (page.rooms) |room| try found.append(a, .{
        .id = room.room_id.bytes,
        .name = room.name,
        .topic = room.topic,
        .alias = if (room.canonical_alias) |alias| alias.bytes else null,
        .members = room.num_joined_members,
        .join_rule = room.join_rule,
        .is_space = room.isSpace(),
        .avatar_url = room.avatar_url,
        .via = via,
    });
    return .{ .directory = .{ .rooms = found.items, .next_batch = page.next_batch } };
}

const Gap = Store.Gap;

/// The newest gap that can be fetched.
pub fn newestGap(gaps: []const Gap) ?Gap {
    var index = gaps.len;
    while (index > 0) {
        index -= 1;
        if (gaps[index].to != null) return gaps[index];
    }
    return null;
}

/// Fetches one page of the newest gap of the room and saves it in one transaction.
fn backfill(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    db: *Store,
    room_id: Text,
) error{ Canceled, ConcurrencyUnavailable, OutOfMemory }!Action.Outcome {
    const storage: Action.Outcome = .{ .failed = .{ .kind = .storage, .retryable = true } };
    const gap = newestGap((db.gaps(a, room_id) catch return storage).items) orelse return .{ .backfilled = .{ .saved = 0, .more = false } };
    const outcome = try matrix.messages.get(http, a, session, .{
        .room_id = room_id,
        .from = gap.to.?,
        .to = gap.from,
        .dir = .backward,
        .limit = page_size,
    }, .{});
    const response = switch (outcome) {
        .received => |response| response,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    // The worker is the only writer of gaps, so the gap cannot be stale.
    const filled = db.fillGap(a, room_id, gap, response.page().*) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoProgress, error.GapExhausted => .{ .failed = .{ .kind = .invalid_response } },
        else => storage,
    };
    const left = (db.gaps(a, room_id) catch return storage).items;
    return .{ .backfilled = .{ .saved = filled.saved, .more = newestGap(left) != null } };
}
