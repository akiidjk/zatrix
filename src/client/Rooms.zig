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
        else => return null,
    }
}

/// `a` is the arena of the action, so outcomes are kept instead of freed.
fn convert(io: std.Io, outcome: anytype) !Action.Outcome {
    return switch (outcome) {
        .failed => |reason| .{ .failed = .from(reason, io) },
        inline else => |payload, tag| @unionInit(Action.Outcome, @tagName(tag), payload),
    };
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
