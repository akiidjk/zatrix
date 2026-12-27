//! Message search. One request is one page: of the server search, which cannot read encrypted
//! rooms, or of a scan of the cached history that decrypts on the fly. Terms, decrypted text and
//! results stay in memory and are never logged.
const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const session_mod = @import("../session.zig");
const Inbox = @import("../Inbox.zig");
const Action = @import("Action.zig");
const Crypto = @import("Crypto.zig");
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Value = std.json.Value;

/// Results of one server page.
const page_size: u32 = 20;
const max_body_bytes = 4 * 1024 * 1024;

pub const Server = struct {
    term: Text,
    /// Null searches every room the server can read.
    room_id: ?Text = null,
    next_batch: ?Text = null,
};

pub const History = struct {
    term: Text,
    /// Encrypted rooms to scan, in this order.
    rooms: []const Text,
    /// Where the scan goes on: the index into `rooms`, and the position of its oldest scanned event.
    room: usize = 0,
    before: ?i64 = null,
    /// Edits and redactions of newer pages of that room, as event JSON.
    // ponytail: grows with the number of edits and redactions of the room, in memory only.
    carry: []const Text = &.{},
    /// Events decrypted by one request.
    limit: u32 = 500,
};

/// Server text, unproven and only fit to be drawn.
pub const Hit = struct {
    room_id: Text,
    event_id: Text,
    sender: Text,
    timestamp_ms: u64,
    snippet: Text,
};

pub const Page = struct {
    hits: []const Hit,
    /// Null when no results follow. A page can be empty while it is set.
    next_batch: ?Text,
};

pub const HistoryPage = struct {
    hits: []const Hit,
    /// The request for older messages, or null when the cache has none.
    next: ?History,
    /// Messages that could not be read, so they were not searched.
    undecryptable: usize,
};

const context_bytes = 40;
const snippet_bytes = 160;

/// One line around the first match of `term`, or null if there is none.
// ponytail: folds ASCII case only. Unicode case folding needs tables that std does not have.
pub fn snippet(a: std.mem.Allocator, body: Text, term: Text) error{OutOfMemory}!?Text {
    const at = std.ascii.findIgnoreCase(body, term) orelse return null;
    return try excerpt(a, body, at);
}

fn excerpt(a: std.mem.Allocator, body: Text, at: usize) error{OutOfMemory}!Text {
    var start = at -| context_bytes;
    while (start > 0 and body[start] & 0xc0 == 0x80) start -= 1;
    var end = @min(body.len, start + snippet_bytes);
    while (end < body.len and body[end] & 0xc0 == 0x80) end -= 1;
    const out = try std.mem.concat(a, u8, &.{ if (start > 0) "…" else "", body[start..end], if (end < body.len) "…" else "" });
    for (out) |*byte| if (std.ascii.isControl(byte.*)) {
        byte.* = ' ';
    };
    return out;
}

/// The room event filter of a server search.
pub fn filter(a: std.mem.Allocator, room_id: ?Text) error{OutOfMemory}![]u8 {
    const one: [1]Text = .{room_id orelse ""};
    const rooms: ?[]const Text = if (room_id != null) &one else null;
    return std.json.Stringify.valueAlloc(a, .{ .limit = page_size, .rooms = rooms }, .{ .emit_null_optional_fields = false });
}

fn parse(a: std.mem.Allocator, bytes: Text) error{OutOfMemory}!?Value {
    const doc = matrix.parseJson(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return doc.value;
}

fn hit(a: std.mem.Allocator, event: Value, room_id: Text, event_id: Text, text: Text) error{OutOfMemory}!?Hit {
    const stamp = Inbox.field(event, "origin_server_ts") orelse return null;
    // The SDK preserves JSON numbers as their original tokens.
    if (stamp != .number_string) return null;
    return .{
        .room_id = try a.dupe(u8, room_id),
        .event_id = try a.dupe(u8, event_id),
        .sender = try a.dupe(u8, Inbox.string(event, "sender") orelse return null),
        .timestamp_ms = std.fmt.parseInt(u64, stamp.number_string, 10) catch return null,
        .snippet = text,
    };
}

/// One page of `POST /search`. `a` is the arena of the action.
pub fn server(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    store: *matrix.SyncStore,
    request: Server,
) !Action.Outcome {
    // The term of one encrypted room never leaves the device, whatever the caller thinks of the room.
    if (request.room_id) |id| {
        const room = store.rooms.getPtr(id) orelse return .{ .failed = .{ .kind = .encryption_unknown } };
        if (Crypto.isEncrypted(room)) return .{ .failed = .{ .kind = .encrypted_room } };
    }
    const found = switch (try matrix.search.search(http, a, session, .{
        .search_term = request.term,
        .keys = &.{.@"content.body"},
        .order_by = .recent,
        .filter = try filter(a, request.room_id),
        .next_batch = request.next_batch,
    }, .{ .max_body_bytes = max_body_bytes })) {
        .page => |page| page,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };

    var events: std.ArrayList(Value) = .empty;
    // The results, then the replacements that the server bundled with them.
    var results: usize = 0;
    for (found.results) |result| {
        try events.append(a, try parse(a, (result.event orelse continue).bytes) orelse continue);
        results += 1;
    }
    for (0..results) |index| {
        const unsigned = Inbox.field(events.items[index], "unsigned") orelse continue;
        const relations = Inbox.field(unsigned, "m.relations") orelse continue;
        try events.append(a, Inbox.field(relations, "m.replace") orelse continue);
    }
    var view = try matrix.RelationView.init(a, events.items);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var hits: std.ArrayList(Hit) = .empty;
    for (events.items[0..results]) |event| {
        if (!std.mem.eql(u8, Inbox.string(event, "type") orelse continue, "m.room.message")) continue;
        const id = Inbox.string(event, "event_id") orelse continue;
        const relation = matrix.relations.decode(event);
        // An edit found by its new text stands for the message it replaces.
        const target = if (relation == .edit) relation.edit.target else id;
        if (view.redacted.contains(id) or view.redacted.contains(target)) continue;
        if ((try seen.getOrPut(a, target)).found_existing) continue;
        const content = view.content(target) orelse
            if (relation == .edit) relation.edit.new_content else view.content(id) orelse continue;
        const body = try Inbox.contentPreview(a, content) orelse continue;
        // The server can match by another word form, and then the start of the message is shown.
        const text = try snippet(a, body, request.term) orelse try excerpt(a, body, 0);
        try hits.append(a, try hit(a, event, Inbox.string(event, "room_id") orelse continue, target, text) orelse continue);
    }
    return .{ .search_page = .{ .hits = hits.items, .next_batch = found.next_batch } };
}

fn isStripped(event: Value) bool {
    const unsigned = Inbox.field(event, "unsigned") orelse return false;
    return Inbox.field(unsigned, "redacted_because") != null;
}

/// Scans at most `request.limit` cached events, newest first. `a` is the arena of the action.
pub fn history(io: std.Io, a: std.mem.Allocator, crypto: *Crypto, db: *Store, request: History) !Action.Outcome {
    if (!Crypto.enabled) return .{ .failed = .{ .kind = .crypto_disabled } };
    if (crypto.getStatus() != .ready) return .{ .failed = .{ .kind = .crypto_unavailable, .retryable = true } };

    var hits: std.ArrayList(Hit) = .empty;
    var carry: std.ArrayList(Text) = .empty;
    try carry.appendSlice(a, request.carry);
    var index = request.room;
    var before = request.before;
    var budget = request.limit;
    var undecryptable: usize = 0;
    // Decrypted events live here, and are wiped with it.
    var scratch: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa);
    defer scratch.deinit();
    while (index < request.rooms.len and budget > 0) {
        _ = scratch.reset(.free_all);
        const wa = scratch.allocator();
        const room_id = request.rooms[index];
        var rows = db.timeline(gpa, room_id, before, budget) catch return .{ .failed = .{ .kind = .storage, .retryable = true } };
        defer rows.deinit();

        var events: std.ArrayList(Value) = .empty;
        for (carry.items) |json| try events.append(wa, try parse(wa, json) orelse continue);
        const first_row = events.items.len;
        for (rows.items) |row| {
            try io.checkCancel();
            before = row.position;
            var event = try parse(wa, try wa.dupe(u8, row.event.bytes)) orelse continue;
            if (std.mem.eql(u8, Inbox.string(event, "type") orelse continue, "m.room.encrypted")) {
                switch (try crypto.decryptUncached(io, wa, room_id, row.event_id, row.event)) {
                    // A redacted event has nothing left to decrypt.
                    .failed => undecryptable += @intFromBool(!isStripped(event)),
                    .event => |inner| event = try Inbox.Reader.normalizeDecryptedEvent(wa, event, inner.value, row.event_id),
                }
            }
            try events.append(wa, event);
        }

        var view = try matrix.RelationView.init(wa, events.items);
        for (events.items[first_row..]) |event| {
            const relation = matrix.relations.decode(event);
            if (relation == .redaction or relation == .edit) {
                try carry.append(a, try std.json.Stringify.valueAlloc(a, event, .{}));
                continue;
            }
            if (!std.mem.eql(u8, Inbox.string(event, "type") orelse continue, "m.room.message")) continue;
            const id = Inbox.string(event, "event_id") orelse continue;
            const content = view.content(id) orelse continue;
            const text = try snippet(a, try Inbox.contentPreview(wa, content) orelse continue, request.term) orelse continue;
            try hits.append(a, try hit(a, event, room_id, id, text) orelse continue);
        }

        const read: u32 = @intCast(rows.items.len);
        if (read < budget) {
            index += 1;
            before = null;
            carry.clearRetainingCapacity();
        }
        budget -= read;
    }
    var next: ?History = null;
    if (index < request.rooms.len) {
        next = request;
        next.?.room = index;
        next.?.before = before;
        next.?.carry = carry.items;
    }
    return .{ .history_page = .{ .hits = hits.items, .next = next, .undecryptable = undecryptable } };
}
