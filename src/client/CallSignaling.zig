//! How calls talk to the homeserver: the `m.call.*` events of a sync, the ones to send, and the
//! credentials for a relay (TURN).
//!
//! What a call sends is worth nothing a minute later. So it waits only in memory, before all other
//! requests, and never in the outbox on the disk. In an encrypted room it is encrypted or not sent.
const std = @import("std");
const matrix = @import("matrix");
const session_mod = @import("../session.zig");
const Inbox = @import("../Inbox.zig");
const Action = @import("Action.zig");
const Crypto = @import("Crypto.zig");
const Ignored = @import("Ignored.zig");
const MediaEngine = @import("../calls/MediaEngine.zig");
const calls = matrix.calls;
const Text = []const u8;
const Value = std.json.Value;
const gpa = session_mod.zeroing_gpa;

pub const Send = struct {
    room_id: Text,
    content: calls.Content,
    /// Set by the worker. A repeated request keeps it, so the server drops a duplicate.
    transaction_id: ?[32]u8 = null,
};

pub const Turn = struct {
    /// Empty if the homeserver has none.
    servers: []const MediaEngine.IceServer = &.{},
    ttl_ms: u64 = 0,
};

/// Keeps the order of the events of a call, before everything that can wait.
pub fn placeIn(queue: []const Action) usize {
    return for (queue, 0..) |action, index| {
        if (!isUrgent(action.request)) break index;
    } else queue.len;
}

pub fn isUrgent(request: Action.Request) bool {
    return request == .send_call or request == .get_turn or request == .rtc_task;
}

const max_attempts = 3;
const max_wait_ms = 2_000;

/// Sends one event of a call. `a` is the arena of the action.
pub fn send(io: std.Io, a: std.mem.Allocator, client: *matrix.SyncClient, crypto: *Crypto, http: *matrix.HttpClient, session: *const matrix.auth.Session, request: *Send) !Action.Outcome {
    if (request.transaction_id == null) request.transaction_id = matrix.send.newTransactionId(io);
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        const outcome = try sendOnce(io, a, client, crypto, http, session, request);
        if (outcome != .failed or !outcome.failed.retryable or attempt == max_attempts) return outcome;
        try std.Io.sleep(io, .fromMilliseconds(@intCast(@min(outcome.failed.retry_after_ms orelse 300, max_wait_ms))), .awake);
    }
}

fn sendOnce(io: std.Io, a: std.mem.Allocator, client: *matrix.SyncClient, crypto: *Crypto, http: *matrix.HttpClient, session: *const matrix.auth.Session, request: *const Send) !Action.Outcome {
    const transaction_id: Text = &request.transaction_id.?;
    // Of an unknown room nobody can say whether it is encrypted.
    const room = client.store.rooms.getPtr(request.room_id) orelse return .{ .failed = .{ .kind = .encryption_unknown } };
    if (!Crypto.isEncrypted(room)) {
        var out = try client.sendCall(a, .{ .room_id = request.room_id, .transaction_id = transaction_id, .content = request.content }, .{});
        switch (out) {
            .sent => |sent| return .{ .sent = .{ .event_id = sent.event_id } },
            .failed => |reason| {
                // The room became encrypted, and the store does not know it yet.
                if (!Crypto.enabled or reason != .encrypted_room) return .{ .failed = .from(reason, io) };
                out.deinit(a);
            },
        }
    }
    const content = calls.toJsonAlloc(a, request.content) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidCall => .{ .failed = .{ .kind = .invalid_request } },
    };
    return switch (try crypto.sendEvent(io, http, session, request.room_id, transaction_id, request.content.eventType(), content)) {
        .sent => |event_id| {
            defer std.heap.c_allocator.free(event_id);
            return .{ .sent = .{ .event_id = try a.dupe(u8, event_id) } };
        },
        .failed => |failure| .{ .failed = failure },
        .unavailable => .{ .failed = .{ .kind = if (Crypto.enabled) .crypto_unavailable else .crypto_disabled } },
    };
}

/// Whether the failure means that the event could only have gone out unencrypted.
pub fn isEncryptionFailure(kind: Action.Failure.Kind) bool {
    return switch (kind) {
        .crypto_disabled, .crypto_unavailable, .crypto, .encrypted_room, .encryption_unknown => true,
        else => false,
    };
}

pub fn fetchTurn(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session) !Action.Outcome {
    switch (try calls.getTurnServer(http, a, session, .{})) {
        .unconfigured => return .{ .turn = .{} },
        .failed => |reason| return .{ .failed = .from(reason, io) },
        .server => |server| {
            const max_uris = 16;
            var uris: std.ArrayList(Text) = .empty;
            for (server.uris) |uri| {
                const known = for ([_]Text{ "turn:", "turns:", "stun:", "stuns:" }) |scheme| {
                    if (std.ascii.startsWithIgnoreCase(uri, scheme)) break true;
                } else false;
                if (known and uris.items.len < max_uris) try uris.append(a, uri);
            }
            if (uris.items.len == 0) return .{ .turn = .{} };
            const servers = try a.dupe(MediaEngine.IceServer, &.{.{ .uris = uris.items, .username = server.username, .credential = server.password }});
            return .{ .turn = .{ .servers = servers, .ttl_ms = server.ttl_seconds *| 1000 } };
        },
    }
}

pub const Incoming = struct {
    room_id: Text,
    sender: Text,
    call: calls.Call,
    age_ms: i64,
};

/// The call events of one sync, in order.
pub const Batch = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    items: []const Incoming = &.{},
    /// When the sync came.
    at: ?std.Io.Timestamp = null,

    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
        self.* = .{};
    }
};

const max_events = 512;

/// Call it once the update is saved and its keys are known. A call that is over within the update, or
/// was taken by another device, is left out, so it never rings.
pub fn collect(io: std.Io, update: *const matrix.SyncClient.Update, store: *const matrix.SyncStore, crypto: *Crypto, own_user: Text) !Batch {
    var batch: Batch = .{ .at = std.Io.Timestamp.now(io, .awake) };
    errdefer batch.deinit();
    const a = batch.arena.allocator();
    const ignored = try Ignored.list(a, store);
    var found: std.ArrayList(Incoming) = .empty;
    for (update.changes.rooms) |change| {
        if (change.membership != .join) continue;
        const room = store.rooms.getPtr(change.room_id) orelse continue;
        const first = found.items.len;
        for (change.timeline) |item| {
            if (found.items.len >= max_events) break;
            const outer = (matrix.parseJson(a, item.event.bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            }).value;
            const kind = Inbox.string(outer, "type") orelse continue;
            var value = outer;
            if (std.mem.eql(u8, kind, "m.room.encrypted")) {
                switch (try crypto.decryptUncached(io, a, change.room_id, item.event_id, item.event)) {
                    .event => |inner| value = try Inbox.Reader.normalizeDecryptedEvent(a, outer, inner.value, item.event_id),
                    .failed => continue,
                }
            } else if (Crypto.isEncrypted(room)) continue; // Anybody on the way could have written it.
            const sender = Inbox.string(outer, "sender") orelse continue;
            if (Ignored.has(ignored, sender)) continue;
            const event = matrix.Event.fromValue(value) catch continue;
            const call = calls.Call.parse(event) catch continue orelse continue;
            // In a group only who is asked for by name is called.
            if (call.body == .invite and call.body.invite.invitee == null and room.joined_member_count > 2) continue;
            try found.append(a, .{ .room_id = try a.dupe(u8, change.room_id), .sender = sender, .call = call, .age_ms = ageOf(outer) });
        }
        var kept = first;
        for (found.items[first..]) |incoming| {
            if (isSettled(found.items[first..], incoming.call.call_id, own_user)) continue;
            found.items[kept] = incoming;
            kept += 1;
        }
        found.shrinkRetainingCapacity(kept);
    }
    batch.items = found.items;
    return batch;
}

fn ageOf(event: Value) i64 {
    return switch (Inbox.field(Inbox.field(event, "unsigned") orelse return 0, "age") orelse return 0) {
        .integer => |age| age,
        .number_string => |digits| std.fmt.parseInt(i64, digits, 10) catch 0,
        else => 0,
    };
}

/// Whether a call of someone else both began and stopped ringing here.
fn isSettled(events: []const Incoming, call_id: Text, own_user: Text) bool {
    var caller: ?Text = null;
    for (events) |event| {
        if (!std.mem.eql(u8, event.call.call_id, call_id)) continue;
        const is_own = std.mem.eql(u8, event.sender, own_user);
        const from_caller = std.mem.eql(u8, event.sender, caller orelse "");
        switch (event.call.body) {
            .invite => if (!is_own) {
                caller = event.sender;
            },
            .hangup, .select_answer => if (from_caller) return true,
            .answer, .reject => if (is_own and caller != null) return true,
            else => {},
        }
    }
    return false;
}
