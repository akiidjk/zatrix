//! Which events of one committed sync batch deserve a notification, by the account push rules.
const std = @import("std");
const matrix = @import("matrix");
const session_mod = @import("../session.zig");
const Crypto = @import("Crypto.zig");
const PushRules = @import("PushRules.zig");
const Ignored = @import("Ignored.zig");
const Inbox = @import("../Inbox.zig");
const Notices = @This();
const gpa = session_mod.zeroing_gpa;
const Text = []const u8;

pub const Notice = struct {
    /// At most one `message` or `invite` per room and batch. `read` says that the room was read.
    kind: enum { message, invite, read },
    room_id: []u8 = &.{},
    /// Names are untrusted: bounded and without control characters.
    room: []u8 = &.{},
    sender: []u8 = &.{},
    /// Address of the picture of the sender in the room, or empty.
    avatar: []u8 = &.{},
    /// Plain text of the latest matching message, or empty. May be decrypted text.
    body: []u8 = &.{},
    count: u32 = 0,
    sound: bool = false,

    pub fn deinit(self: *Notice) void {
        gpa.free(self.room_id);
        gpa.free(self.room);
        gpa.free(self.sender);
        gpa.free(self.avatar);
        gpa.free(self.body);
        self.* = undefined;
    }
};

pub const List = std.ArrayList(Notice);

pub fn free(list: *List) void {
    for (list.items) |*notice| notice.deinit();
    list.deinit(gpa);
    list.* = .empty;
}

const Value = std.json.Value;
const max_name_bytes = 80;
const max_body_bytes = 200;

/// Reads `store` after `update` was committed to it. Free the result with `free`.
pub fn collect(io: std.Io, update: *const matrix.SyncClient.Update, store: *const matrix.SyncStore, crypto: *Crypto, own_user: Text) !List {
    var list: List = .empty;
    errdefer free(&list);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ruleset = try PushRules.ruleset(a, store) orelse try PushRules.defaults(a, own_user);
    const own = matrix.UserId.parseHistorical(own_user) catch return list;
    const ignored = try Ignored.list(a, store);

    for (update.changes.rooms) |change| {
        const room = store.rooms.getPtr(change.room_id) orelse continue;
        if (change.membership == .invite) {
            if (try invite(a, change, room, ruleset, own, ignored)) |notice| try append(&list, notice);
            continue;
        }
        if (change.membership != .join) continue;

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var was_read = false;
        if (update.response.batch().rooms.join.map.get(change.room_id)) |batch| {
            for (batch.ephemeral.events) |raw| {
                const receipt = try parse(a, raw.bytes) orelse continue;
                if (!std.mem.eql(u8, Inbox.string(receipt, "type") orelse "", "m.receipt")) continue;
                const content = Inbox.field(receipt, "content") orelse continue;
                if (content != .object) continue;
                for (content.object.keys(), content.object.values()) |event_id, kinds| {
                    for ([_]Text{ "m.read", "m.read.private" }) |kind| {
                        if (Inbox.field(Inbox.field(kinds, kind) orelse continue, own_user) == null) continue;
                        was_read = true;
                        try seen.put(a, event_id, {});
                    }
                }
            }
        }
        for (change.account_data) |write| {
            if (!std.mem.eql(u8, write.key.event_type, "m.fully_read")) continue;
            const content = Inbox.field(try parse(a, write.event.bytes) orelse continue, "content") orelse continue;
            try seen.put(a, Inbox.string(content, "event_id") orelse continue, {});
            was_read = true;
        }

        const events = try a.alloc(?Value, change.timeline.len);
        var redacted: std.StringHashMapUnmanaged(void) = .empty;
        // Events up to here were read, or came before the user joined or answered.
        var unread_from: usize = 0;
        for (change.timeline, events, 0..) |item, *event, index| {
            event.* = try parse(a, item.event.bytes);
            const value = event.* orelse continue;
            const kind = Inbox.string(value, "type") orelse continue;
            if (std.mem.eql(u8, kind, "m.room.redaction")) {
                const target = Inbox.string(value, "redacts") orelse
                    Inbox.string(Inbox.field(value, "content") orelse .null, "redacts");
                if (target) |id| try redacted.put(a, id, {});
            }
            const is_own = std.mem.eql(u8, Inbox.string(value, "sender") orelse "", own_user) and isOwnAction(value);
            if (is_own) was_read = true;
            if (is_own or seen.contains(item.event_id)) unread_from = index + 1;
        }
        if (was_read) try append(&list, .{ .kind = .read, .room_id = try gpa.dupe(u8, change.room_id) });
        if (unread_from >= events.len) continue;

        var context = try matrix.push_rules.roomContext(gpa, room, change.room_id, own);
        defer context.deinit();
        // The sender and the own user are both in the room, though the summary can be older than that
        // and lazy loading can leave a member out. The rules for one-to-one rooms need the right count.
        context.context.member_count = @max(context.context.member_count orelse 0, 2);
        var found: Notice = .{ .kind = .message };
        var latest: Value = .null;
        for (change.timeline[unread_from..], events[unread_from..]) |item, parsed| {
            var value = parsed orelse continue;
            if (redacted.contains(item.event_id)) continue;
            // The server may have sent it before it knew.
            if (Ignored.has(ignored, Inbox.string(value, "sender") orelse "")) continue;
            if (Inbox.field(value, "unsigned")) |unsigned| if (Inbox.field(unsigned, "redacted_because") != null) continue;
            if (std.mem.eql(u8, Inbox.string(value, "type") orelse "", "m.room.encrypted")) {
                switch (try crypto.decrypt(io, a, change.room_id, item.event_id, item.event)) {
                    .event => |inner| value = try Inbox.Reader.normalizeDecryptedEvent(a, value, inner.value, item.event_id),
                    // Only rules on the envelope can match.
                    .failed => {},
                }
            }
            // A call rings, or is missed, but is no message.
            if (std.mem.startsWith(u8, Inbox.string(value, "type") orelse "", "m.call.")) continue;
            const event = matrix.Event.fromValue(value) catch continue;
            const match = matrix.push_rules.evaluate(ruleset, event, context.context) orelse blk: {
                // The server sees only the envelope, so for a message its rules count too.
                if (!std.mem.eql(u8, Inbox.string(value, "type") orelse "", "m.room.message")) continue;
                break :blk matrix.push_rules.evaluate(ruleset, matrix.Event.fromValue(parsed.?) catch continue, context.context) orelse continue;
            };
            if (!match.actions.notify()) continue;
            found.count += 1;
            found.sound = found.sound or match.actions.sound() != null;
            latest = value;
        }
        if (found.count == 0) continue;

        errdefer found.deinit();
        found.room_id = try gpa.dupe(u8, change.room_id);
        var name_arena: std.heap.ArenaAllocator = .init(gpa);
        defer name_arena.deinit();
        found.room = try plain(try Inbox.title(name_arena.allocator(), room, change.room_id), max_name_bytes);
        const sender = Inbox.string(latest, "sender") orelse "";
        found.sender = try plain(try memberText(a, room, sender, "displayname") orelse Inbox.localpart(sender), max_name_bytes);
        found.avatar = try gpa.dupe(u8, try memberText(a, room, sender, "avatar_url") orelse "");
        if (Inbox.field(latest, "content")) |content| {
            found.body = try plain(try Inbox.contentPreview(a, content) orelse "", max_body_bytes);
        }
        try list.append(gpa, found);
    }
    return list;
}

/// The notice for an invite that is new in `change`. Its state is unproven.
fn invite(a: std.mem.Allocator, change: matrix.SyncStore.RoomChange, room: *const matrix.SyncStore.Room, ruleset: matrix.push_rules.Ruleset, own: matrix.UserId, ignored: []const Text) !?Notice {
    const value = for (change.state) |write| {
        if (std.mem.eql(u8, write.key.event_type, "m.room.member") and std.mem.eql(u8, write.key.state_key, own.bytes)) break try parse(a, write.event.bytes) orelse return null;
    } else return null;
    const sender = Inbox.string(value, "sender") orelse return null;
    if (Ignored.has(ignored, sender)) return null;
    var context = try matrix.push_rules.roomContext(gpa, room, change.room_id, own);
    defer context.deinit();
    const match = matrix.push_rules.evaluate(ruleset, matrix.Event.fromValue(value) catch return null, context.context) orelse return null;
    if (!match.actions.notify()) return null;

    const name = try memberText(a, room, sender, "displayname") orelse Inbox.localpart(sender);
    const title = try Inbox.title(a, room, change.room_id);
    var notice: Notice = .{ .kind = .invite, .count = 1, .sound = match.actions.sound() != null };
    errdefer notice.deinit();
    notice.room_id = try gpa.dupe(u8, change.room_id);
    // A private chat has no name of its own.
    notice.room = try plain(if (std.mem.eql(u8, title, change.room_id)) name else title, max_name_bytes);
    notice.sender = try plain(name, max_name_bytes);
    notice.avatar = try gpa.dupe(u8, try memberText(a, room, sender, "avatar_url") orelse "");
    return notice;
}

/// Takes ownership of `notice`.
fn append(list: *List, notice: Notice) !void {
    var owned = notice;
    errdefer owned.deinit();
    try list.append(gpa, owned);
}

/// Whether an event of the own user shows that they saw the room. A profile change reaches every
/// room, so among member events only a join counts.
fn isOwnAction(event: Value) bool {
    if (!std.mem.eql(u8, Inbox.string(event, "type") orelse "", "m.room.member")) return true;
    const before = Inbox.field(Inbox.field(event, "unsigned") orelse .null, "prev_content") orelse .null;
    const after = Inbox.field(event, "content") orelse .null;
    return std.mem.eql(u8, Inbox.string(after, "membership") orelse "", "join") and
        !std.mem.eql(u8, Inbox.string(before, "membership") orelse "", "join");
}

fn parse(a: std.mem.Allocator, bytes: Text) !?Value {
    const doc = matrix.parseJson(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return doc.value;
}

fn memberText(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, user: Text, key: Text) !?Text {
    const raw = room.stateEvent("m.room.member", user) orelse return null;
    const event = try parse(a, raw.bytes) orelse return null;
    return Inbox.string(Inbox.field(event, "content") orelse return null, key);
}

/// One bounded line: whitespace and control characters become single spaces, direction overrides
/// and invalid UTF-8 are dropped.
fn plain(text: Text, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, @min(text.len, max));
    var view = std.unicode.Utf8View.init(text) catch return out.toOwnedSlice(gpa);
    var it = view.iterator();
    var space = false;
    while (it.nextCodepointSlice()) |slice| {
        const point = std.unicode.utf8Decode(slice) catch unreachable;
        switch (point) {
            0...0x20, 0x7f...0xa0, 0x2028, 0x2029 => space = out.items.len > 0,
            0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => {},
            else => {
                if (out.items.len + slice.len + @intFromBool(space) > max) break;
                if (space) try out.append(gpa, ' ');
                space = false;
                try out.appendSlice(gpa, slice);
            },
        }
    }
    return out.toOwnedSlice(gpa);
}
