//! The JSON of a stored event for the user to read. Keys and tokens are taken out, so that a copy of
//! it opens nothing.
const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const session_mod = @import("../session.zig");
const Action = @import("Action.zig");
const Crypto = @import("Crypto.zig");
const Text = []const u8;
const Value = std.json.Value;

/// As the server sent it.
event: Text,
/// What was inside an encrypted event, if it could be decrypted.
decrypted: ?Text = null,

const removed = "[removed by Zatrix]";

/// Reads the event at `position`. `a` is the arena of the action.
pub fn load(io: std.Io, a: std.mem.Allocator, crypto: *Crypto, db: *Store, room_id: Text, event_id: Text, position: i64) !Action.Outcome {
    var rows = db.timeline(session_mod.zeroing_gpa, room_id, position +| 1, 1) catch return .{ .failed = .{ .kind = .storage, .retryable = true } };
    defer rows.deinit();
    if (rows.items.len == 0 or !std.mem.eql(u8, rows.items[0].event_id, event_id)) return .{ .failed = .{ .kind = .not_found } };
    const row = rows.items[0];
    const outer = (matrix.parseJson(a, row.event.bytes) catch return .{ .failed = .{ .kind = .invalid_response } }).value;
    var decrypted: ?Text = null;
    const kind = @import("../Inbox.zig").string(outer, "type") orelse "";
    if (std.mem.eql(u8, kind, "m.room.encrypted")) switch (try crypto.decryptUncached(io, a, room_id, event_id, row.event)) {
        .event => |inner| decrypted = try print(a, inner.value),
        .failed => {},
    };
    return .{ .source = .{ .event = try print(a, outer), .decrypted = decrypted } };
}

/// Both events as one JSON document, or the only one.
pub fn copy(self: @This(), a: std.mem.Allocator) error{OutOfMemory}!Text {
    const inner = self.decrypted orelse return self.event;
    return std.fmt.allocPrint(a, "{{\n\"decrypted\": {s},\n\"encrypted\": {s}\n}}", .{ inner, self.event });
}

fn print(a: std.mem.Allocator, value: Value) error{OutOfMemory}!Text {
    return std.json.Stringify.valueAlloc(a, try withoutSecrets(a, value), .{ .whitespace = .indent_2 });
}

/// The key of an encrypted file is in its event, and other clients can put anything into theirs.
fn withoutSecrets(a: std.mem.Allocator, value: Value) error{OutOfMemory}!Value {
    switch (value) {
        .object => |object| {
            var next: std.json.ObjectMap = .empty;
            const is_key = object.contains("kty");
            for (object.keys(), object.values()) |name, inner| {
                try next.put(a, name, if (isSecret(name) or (is_key and std.mem.eql(u8, name, "k"))) .{ .string = removed } else try withoutSecrets(a, inner));
            }
            return .{ .object = next };
        },
        .array => |array| {
            var next: std.json.Array = .init(a);
            for (array.items) |inner| try next.append(try withoutSecrets(a, inner));
            return .{ .array = next };
        },
        else => return value,
    }
}

fn isSecret(name: Text) bool {
    // A session description and its candidates have network addresses and the fingerprints of a call.
    return for ([_]Text{ "sdp", "candidate", "candidates", "access_token", "refresh_token", "login_token", "session_key", "session_data", "private_key", "secret", "passphrase", "password", "recovery_key", "chain_key" }) |secret| {
        if (std.ascii.eqlIgnoreCase(name, secret)) break true;
    } else false;
}

test "the source of an event keeps its numbers and has neither file keys nor tokens" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const event =
        \\{"origin_server_ts":12345678901234567890,"content":{"k":"kept","file":{"key":{"kty":"oct","k":"SECRETKEY"}},"list":[{"access_token":"SECRETTOKEN"}],"session_key":{"x":"SECRETSESSION"},"offer":{"type":"offer","sdp":"SECRETSDP"},"candidates":[{"candidate":"SECRETICE"}],"session_id":"public"}}
    ;
    const shown = try print(a, (try matrix.parseJson(a, event)).value);
    try std.testing.expect(std.mem.find(u8, shown, "SECRET") == null);
    for ([_]Text{ "12345678901234567890", "\"k\": \"kept\"", "\"k\": \"" ++ removed ++ "\"", "\"session_id\": \"public\"" }) |part| {
        try std.testing.expect(std.mem.find(u8, shown, part) != null);
    }
    // The copy of both is one valid document.
    const both = try copy(.{ .event = shown, .decrypted = "{\"type\": \"m.room.message\"}" }, a);
    try std.testing.expect((try std.json.parseFromSliceLeaky(Value, a, both, .{})).object.get("encrypted") != null);
}
