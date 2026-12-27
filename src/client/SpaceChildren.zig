//! The places of rooms in a Space, and changes to them. A Space gives a place with the `order` of an
//! `m.space.child` event, which is compared byte by byte. A child without one comes last.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const Text = []const u8;
const Value = std.json.Value;

/// The longest `order` that the specification allows.
pub const max_order = 50;
const lowest = 0x20;
const highest = 0x7E;

/// What one child gets. Null keeps what the server has.
pub const Change = struct { room_id: Text, order: ?Text = null, suggested: ?bool = null };
pub const Update = struct { space_id: Text, changes: []const Change };

pub fn isValid(order: Text) bool {
    if (order.len == 0 or order.len > max_order) return false;
    for (order) |byte| if (byte < lowest or byte > highest) return false;
    return true;
}

/// Compares two places. No place, or one that is not valid, comes after every valid one.
pub fn compare(x: ?Text, y: ?Text) std.math.Order {
    const a = if (x) |order| if (isValid(order)) order else null else null;
    const b = if (y) |order| if (isValid(order)) order else null else null;
    if (a == null or b == null) return std.math.order(@intFromBool(a == null), @intFromBool(b == null));
    return std.mem.order(u8, a.?, b.?);
}

/// A valid order with `before < result < after`, where null has no limit. Returns null if there is
/// none, as between "a" and "a ". The result is a part of `buffer`.
pub fn between(before: ?Text, after: ?Text, buffer: *[max_order]u8) ?Text {
    if (before) |order| if (!isValid(order)) return null;
    if (after) |order| if (!isValid(order)) return null;
    const low = before orelse "";
    var high = after;
    for (0..max_order) |index| {
        // The end of a string is below every byte that can follow it.
        const from: u8 = if (index < low.len) low[index] else lowest - 1;
        const to: u8 = if (high) |order| (if (index < order.len) order[index] else return null) else highest + 1;
        if (from > to) return null;
        if (to - from > 1) {
            buffer[index] = from + (to - from) / 2;
            return buffer[0 .. index + 1];
        }
        if (index >= low.len) {
            // Only the lowest byte fits, and it is a result by itself if `after` goes on.
            buffer[index] = lowest;
            if (index + 1 < high.?.len) return buffer[0 .. index + 1];
            return null;
        }
        buffer[index] = from;
        if (from < to) high = null;
    }
    return null;
}

/// The `index`th of `count` evenly spaced orders of the same length, with room between them.
fn spaced(index: usize, count: usize) [3]u8 {
    const base = highest - lowest + 1;
    var value = (index + 1) * (base * base * base) / (count + 1);
    var order: [3]u8 = undefined;
    for (0..order.len) |at| {
        order[order.len - 1 - at] = @intCast(lowest + value % base);
        value /= base;
    }
    return order;
}

pub const Placed = struct { index: usize, order: Text };

/// The orders to write after the child at `index` was moved there. `orders` are the ones of all
/// children in their new sequence. Mostly one is enough. Without room between the neighbours, or
/// after a child without an order, those from the start get new ones.
pub fn place(a: std.mem.Allocator, orders: []const ?Text, index: usize) error{OutOfMemory}![]const Placed {
    if (index == 0 or orders[index - 1] != null) {
        var buffer: [max_order]u8 = undefined;
        const after = if (index + 1 < orders.len) orders[index + 1] else null;
        if (between(if (index > 0) orders[index - 1] else null, after, &buffer)) |order| {
            return try a.dupe(Placed, &.{.{ .index = index, .order = try a.dupe(u8, order) }});
        }
    }
    var count = index + 1;
    for (orders, 1..) |order, end| if (order != null) {
        count = @max(count, end);
    };
    var placed: std.ArrayList(Placed) = .empty;
    for (orders[0..count], 0..) |old, at| {
        const order = spaced(at, count);
        if (old) |same| if (std.mem.eql(u8, same, &order)) continue;
        try placed.append(a, .{ .index = at, .order = try a.dupe(u8, &order) });
    }
    return placed.items;
}

/// Reads each child from the server and writes it back with the change, so that its servers and what
/// other clients keep there stay. Stops at the first failure.
pub fn update(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    request: Update,
) error{ Canceled, ConcurrencyUnavailable, OutOfMemory }!Action.Outcome {
    for (request.changes) |change| {
        if (change.order) |order| if (!isValid(order)) return .{ .failed = .{ .kind = .invalid_request } };
        const bytes = switch (try matrix.rooms.getState(http, a, session, .{
            .room_id = request.space_id,
            .event_type = "m.space.child",
            .state_key = change.room_id,
        }, .{})) {
            .content => |bytes| bytes,
            .failed => |reason| return .{ .failed = .from(reason, io) },
        };
        // Numbers keep their text.
        var content = std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failed = .{ .kind = .invalid_response } },
        };
        if (content != .object) return .{ .failed = .{ .kind = .invalid_response } };
        // Without servers it is no child any more, and a change must not bring it back.
        const via = content.object.get("via") orelse Value.null;
        if (via != .array or via.array.items.len == 0) return .{ .failed = .{ .kind = .not_found } };

        var is_new = false;
        if (change.order) |order| {
            const old = content.object.get("order") orelse Value.null;
            is_new = old != .string or !std.mem.eql(u8, old.string, order);
            try content.object.put(a, "order", .{ .string = order });
        }
        if (change.suggested) |suggested| {
            const old = content.object.get("suggested") orelse Value.null;
            is_new = is_new or (old == .bool and old.bool) != suggested;
            try content.object.put(a, "suggested", .{ .bool = suggested });
        }
        if (!is_new) continue;
        switch (try matrix.rooms.putState(http, a, session, .{
            .room_id = request.space_id,
            .event_type = "m.space.child",
            .state_key = change.room_id,
            .content = try std.json.Stringify.valueAlloc(a, content, .{}),
        }, .{})) {
            .sent => {},
            .failed => |reason| return .{ .failed = .from(reason, io) },
        }
    }
    return .done;
}
