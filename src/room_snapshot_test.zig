//! The room snapshots of the worker: what a sync does not name is shared with the snapshot before, and
//! each one still shows exactly what reading the whole store again would.
const std = @import("std");
const matrix = @import("matrix");
const Inbox = @import("Inbox.zig");
const session_mod = @import("session.zig");
const Party = @import("moderation_test.zig").Party;
const Worker = Inbox.Worker;
const Rooms = @FieldType(Worker, "rooms");
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

test "a message in one room leaves what the snapshot holds of the others in place" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try waitSync(&party, 0);
    const members = (try roomOf(&party.worker, "!room:matrix.test")).members;
    try std.testing.expectEqual(3, members.len);

    // The sync under way may have been answered before the change, but the one after it has it.
    const syncs = party.worker.syncs;
    const count = party.worker.room_changes;
    try party.hub.receiveMessage("!other:matrix.test", "@alice:matrix.test", "{\"msgtype\":\"m.text\",\"body\":\"hi\"}");
    try waitSync(&party, syncs + 1);
    try std.testing.expect(party.worker.room_changes > count);
    try std.testing.expectEqual(members.ptr, (try roomOf(&party.worker, "!room:matrix.test")).members.ptr);

    // A new name is read, also with the rest in place.
    const before = party.worker.syncs;
    try party.hub.setState("!room:matrix.test", "m.room.member", "@bob:matrix.test", "@bob:matrix.test", "{\"membership\":\"join\",\"displayname\":\"Bobby\"}");
    try waitSync(&party, before + 1);
    try std.testing.expectEqualStrings("Bobby", Inbox.nameOf((try roomOf(&party.worker, "!room:matrix.test")).members, "@bob:matrix.test").?);
}

fn roomOf(worker: *const Worker, id: Text) error{NoRoom}!Inbox.Room {
    return for (worker.rooms.items) |room| {
        if (std.mem.eql(u8, room.id, id)) break room;
    } else error.NoRoom;
}

fn waitSync(party: *Party, after: u64) !void {
    for (0..60_000) |_| {
        _ = party.worker.poll(io, party.root, &party.session, party.keyring.store(), false);
        if (party.worker.syncs > after) return;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

test "after any sync, a snapshot is the same as one that reads every room again" {
    var seen: Seen = .{};
    for (0..4) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try compareRandomSyncs(seed, 250, &seen);
    }
    // Two empty snapshots are the same too.
    inline for (@typeInfo(Seen).@"struct".field_names) |name| {
        errdefer std.debug.print("never seen: {s}\n", .{name});
        try std.testing.expect(@field(seen, name));
    }
}

const Seen = struct {
    avatars: bool = false,
    tags: bool = false,
    packs: bool = false,
    shares: bool = false,
    callers: bool = false,
    direct: bool = false,
    mode: bool = false,
    invites: bool = false,
    ignored: bool = false,
    nested: bool = false,
    moderation: bool = false,

    fn note(self: *Seen, rooms: Rooms) void {
        for (rooms.items) |room| {
            if (room.avatars.count() > 0) self.avatars = true;
            if (room.tags.len > 0) self.tags = true;
            if (room.packs.len > 0) self.packs = true;
            if (room.shares.len > 0) self.shares = true;
            if (room.rtc) |rtc| if ((rtc.participant_count orelse 0) > 0) {
                self.callers = true;
            };
            if (room.direct_user != null) self.direct = true;
            if ((room.notify_mode orelse .default) != .default) self.mode = true;
        }
        if (rooms.invites.len > 0) self.invites = true;
        if (rooms.ignored.len > 0) self.ignored = true;
        for (rooms.spaces) |space| if (!space.top_level) {
            self.nested = true;
        };
        if (rooms.moderation != null) self.moderation = true;
    }
};

fn compareRandomSyncs(seed: u64, steps: usize, seen: *Seen) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var session = try matrix.auth.Session.init(gpa, .{ .base_url = "https://matrix.test", .user_id = "@u0:x", .device_id = "DEV", .access_token = "tok" });
    defer session.deinit(gpa);
    var db = try (try Inbox.CacheKey.fromSession(root, &session)).open(io);
    defer db.close();
    var worker: Worker = .{};
    defer worker.deinit(io);
    worker.http = .init(gpa, io);
    worker.client = .init(gpa, &worker.http.?, &session);

    var random: std.Random.DefaultPrng = .init(seed);
    // As the UI thread, which keeps the last snapshot and frees the one before while the next is made.
    var shown: ?Rooms = null;
    defer if (shown) |*rooms| rooms.deinit();
    var copy: ?Rooms = null;
    defer if (copy) |*rooms| rooms.deinit();
    var now_ms: u64 = 1_700_000_000_000;
    for (0..steps) |step| {
        now_ms += random.random().uintLessThan(u64, 60);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var batch: Batch = .{ .a = arena.allocator(), .random = random.random(), .step = step, .now_ms = now_ms };
        const body = try batch.make();
        errdefer std.debug.print("step {d}: {s}\n", .{ step, body });
        if (batch.random.uintLessThan(u32, 25) == 0) {
            // What a lost connection does.
            worker.dropClient();
            const saved = try db.load(gpa);
            worker.client = .init(gpa, &worker.http.?, &session);
            worker.client.?.store = saved;
        }
        const store = &worker.client.?.store;
        if (batch.random.uintLessThan(u32, 40) == 0) {
            if (worker.moderation_focus) |*old| old.deinit();
            worker.moderation_focus = try .init(step, .{ .focus_moderation = .{ .room_id = try batch.roomId(), .bans = true } });
        }
        const doc = try matrix.sync.parseBatch(gpa, body);
        defer doc.deinit();
        var changes = try store.applyAt(if (store.next_batch) |token| try arena.allocator().dupe(u8, token) else null, &doc.value, now_ms);
        defer changes.deinit();
        try db.save(gpa, changes);

        worker.pieces.forget(store, changes);
        var freeing: ?std.Thread = null;
        if (shown) |old| freeing = try std.Thread.spawn(.{}, free, .{old});
        shown = null;
        defer if (freeing) |thread| thread.join();
        var next = try worker.snapshotRoomsAt(now_ms);
        {
            errdefer next.deinit();
            const kept = worker.pieces;
            worker.pieces = .{};
            defer {
                worker.pieces.deinit();
                worker.pieces = kept;
            }
            var full = try worker.snapshotRoomsAt(now_ms);
            errdefer full.deinit();
            try expectSame(full, next, "rooms");
            seen.note(full);
            // The snapshot that was shown until now still is what it was.
            if (copy) |*old| old.deinit();
            copy = full;
        }
        shown = next;
    }
    try expectSame(copy.?, shown.?, "last");
}

fn free(rooms: Rooms) void {
    var owned = rooms;
    owned.deinit();
}

/// Compares everything that a snapshot tells, and not how it is stored.
fn expectSame(expected: anytype, actual: @TypeOf(expected), name: Text) !void {
    const T = @TypeOf(expected);
    errdefer std.debug.print("in {s}\n", .{name});
    if (T == Text) return std.testing.expectEqualStrings(expected, actual);
    if (T == std.StringHashMapUnmanaged(Text)) {
        try std.testing.expectEqual(expected.count(), actual.count());
        var entries = expected.iterator();
        while (entries.next()) |entry| try expectSame(@as(?Text, entry.value_ptr.*), actual.get(entry.key_ptr.*), entry.key_ptr.*);
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names) |field| {
            if (comptime T == Rooms and (std.mem.eql(u8, field, "arena") or std.mem.eql(u8, field, "pieces"))) continue;
            try expectSame(@field(expected, field), @field(actual, field), field);
        },
        .optional => {
            try std.testing.expectEqual(expected == null, actual == null);
            if (expected) |value| try expectSame(value, actual.?, name);
        },
        .pointer => {
            comptime std.debug.assert(@typeInfo(T).pointer.size == .slice);
            try std.testing.expectEqual(expected.len, actual.len);
            for (expected, actual) |x, y| try expectSame(x, y, name);
        },
        .@"union" => switch (expected) {
            inline else => |value, tag| {
                try std.testing.expectEqual(tag, std.meta.activeTag(actual));
                try expectSame(value, @field(actual, @tagName(tag)), name);
            },
        },
        else => try std.testing.expectEqual(expected, actual),
    }
}

/// One random sync of an account with a few rooms, of which the first ones are Spaces.
const Batch = struct {
    a: std.mem.Allocator,
    random: std.Random,
    step: usize,
    now_ms: u64,
    events: usize = 0,

    const room_count = 12;
    const space_count = 4;
    const Error = error{OutOfMemory};

    fn print(self: *Batch, comptime format: Text, args: anytype) Error!Text {
        return std.fmt.allocPrint(self.a, format, args);
    }

    fn below(self: *Batch, end: usize) usize {
        return self.random.uintLessThan(usize, end);
    }

    fn roomId(self: *Batch) Error!Text {
        return self.print("!r{d}:x", .{self.below(room_count)});
    }

    fn user(self: *Batch) Error!Text {
        return self.print("@u{d}:x", .{self.below(7)});
    }

    fn make(self: *Batch) Error!Text {
        // The first one names every room, as an initial sync does.
        const named = if (self.step == 0) room_count else self.below(3);
        var sections: [3]std.ArrayList(Text) = @splat(.empty);
        var used: [room_count]bool = @splat(false);
        for (0..named) |i| {
            const index = if (self.step == 0) i else self.below(room_count);
            if (used[index]) continue;
            used[index] = true;
            const kind: usize = if (self.step == 0) 0 else switch (self.below(12)) {
                0 => 1,
                1 => 2,
                else => 0,
            };
            try sections[kind].append(self.a, switch (kind) {
                0 => try self.joined(index),
                1 => try self.print("\"!r{d}:x\":{{\"invite_state\":{{\"events\":[{s},{s},{s}]}}}}", .{
                    index,
                    try self.create(index),
                    try self.event("m.room.name", "", try self.print("{{\"name\":\"Invite {d}\"}}", .{self.below(3)})),
                    try self.print("{{\"type\":\"m.room.member\",\"state_key\":\"@u0:x\",\"sender\":\"{s}\",\"content\":{{\"membership\":\"invite\"}}}}", .{try self.user()}),
                }),
                else => try self.print("\"!r{d}:x\":{{\"state_after\":{{\"events\":[{s}]}}}}", .{ index, try self.member("@u0:x", "leave") }),
            });
        }
        var account: std.ArrayList(Text) = .empty;
        if (self.step == 0 or self.below(6) == 0) try account.append(self.a, try self.accountData());
        return self.print("{{\"next_batch\":\"s{d}\",\"account_data\":{{\"events\":[{s}]}},\"rooms\":{{\"join\":{{{s}}},\"invite\":{{{s}}},\"leave\":{{{s}}}}}}}", .{
            self.step,
            try self.join(account.items),
            try self.join(sections[0].items),
            try self.join(sections[1].items),
            try self.join(sections[2].items),
        });
    }

    fn join(self: *Batch, parts: []const Text) Error!Text {
        return std.mem.join(self.a, ",", parts);
    }

    fn event(self: *Batch, kind: Text, state_key: Text, content: Text) Error!Text {
        self.events += 1;
        return self.print("{{\"type\":\"{s}\",\"state_key\":\"{s}\",\"sender\":\"{s}\",\"event_id\":\"$e{d}_{d}\",\"origin_server_ts\":{d},\"content\":{s}}}", .{
            kind,                         state_key, if (std.mem.startsWith(u8, state_key, "@")) state_key else "@u0:x", self.step, self.events,
            self.now_ms - self.below(50), content,
        });
    }

    fn create(self: *Batch, index: usize) Error!Text {
        const about = if (index < space_count) ",\"type\":\"m.space\"" else if (index == space_count) ",\"type\":\"org.matrix.msc3401.call\"" else if (index == space_count + 1) ",\"predecessor\":{\"room_id\":\"!old:x\"}" else "";
        return self.event("m.room.create", "", try self.print("{{\"room_version\":\"11\"{s}}}", .{about}));
    }

    fn member(self: *Batch, user_id: Text, membership: Text) Error!Text {
        const picture = if (self.random.boolean()) try self.print(",\"avatar_url\":\"mxc://x/{d}\"", .{self.below(4)}) else "";
        const name = if (self.random.boolean()) try self.print(",\"displayname\":\"Name {d}\"", .{self.below(9)}) else "";
        return self.event("m.room.member", user_id, try self.print("{{\"membership\":\"{s}\"{s}{s}}}", .{ membership, name, picture }));
    }

    fn joined(self: *Batch, index: usize) Error!Text {
        var state: std.ArrayList(Text) = .empty;
        var timeline: std.ArrayList(Text) = .empty;
        var account: std.ArrayList(Text) = .empty;
        // A room that was only known by its invite has no state of its own yet.
        try state.appendSlice(self.a, if (self.step == 0 or self.below(4) == 0) &.{ try self.create(index), try self.member("@u0:x", "join") } else &.{});
        for (0..self.below(3) + @as(usize, if (self.step == 0) 8 else 0)) |_| try state.append(self.a, try self.stateEvent());
        for (0..self.below(3)) |_| try timeline.append(self.a, switch (self.below(4)) {
            0 => try self.print("{{\"type\":\"m.room.redaction\",\"sender\":\"@u1:x\",\"event_id\":\"$r{d}_{d}\",\"origin_server_ts\":5,\"redacts\":\"$e{d}_{d}\",\"content\":{{\"redacts\":\"$e{d}_{d}\"}}}}", .{ self.step, timeline.items.len, 0, self.below(90) + 1, 0, self.below(90) + 1 }),
            1 => try self.sticky(timeline.items.len),
            else => try self.print("{{\"type\":\"m.room.message\",\"sender\":\"@u1:x\",\"event_id\":\"$m{d}_{d}\",\"origin_server_ts\":5,\"content\":{{\"msgtype\":\"m.text\",\"body\":\"hi\"}}}}", .{ self.step, timeline.items.len }),
        });
        if (self.below(4) == 0) try account.append(self.a, switch (self.below(3)) {
            0 => try self.print("{{\"type\":\"m.tag\",\"content\":{{\"tags\":{{\"m.favourite\":{{\"order\":0.{d}}},\"u.work{d}\":{{}}}}}}}}", .{ self.below(9), self.below(3) }),
            1 => "{\"type\":\"m.tag\",\"content\":{\"tags\":{\"m.lowpriority\":{}}}}",
            else => try self.print("{{\"type\":\"m.marked_unread\",\"content\":{{\"unread\":{}}}}}", .{self.random.boolean()}),
        });
        const summary = if (self.below(4) == 0) try self.print(",\"summary\":{{\"m.heroes\":[\"{s}\"],\"m.joined_member_count\":{d}}}", .{ try self.user(), self.below(20) }) else "";
        const unread = if (self.below(3) == 0) try self.print(",\"unread_notifications\":{{\"notification_count\":{d},\"highlight_count\":{d}}}", .{ self.below(9), self.below(2) }) else "";
        return self.print("\"!r{d}:x\":{{\"{s}\":{{\"events\":[{s}]}},\"timeline\":{{\"limited\":{},\"prev_batch\":\"p\",\"events\":[{s}]}},\"ephemeral\":{{\"events\":[{{\"type\":\"m.typing\",\"content\":{{\"user_ids\":[\"@u1:x\"]}}}}]}},\"account_data\":{{\"events\":[{s}]}}{s}{s}}}", .{
            index,                         if (self.random.boolean()) "state" else "state_after", try self.join(state.items), self.below(9) == 0,
            try self.join(timeline.items), try self.join(account.items),                          summary,                    unread,
        });
    }

    fn sticky(self: *Batch, index: usize) Error!Text {
        // Some are over within the test.
        const lasts: usize = if (self.random.boolean()) 30 else 600_000;
        return self.print("{{\"type\":\"org.matrix.msc4143.rtc.member\",\"sender\":\"@u2:x\",\"event_id\":\"$s{d}_{d}\",\"origin_server_ts\":{d},\"msc4354_sticky\":{{\"duration_ms\":{d}}},\"unsigned\":{{\"msc4354_sticky_duration_ttl_ms\":{d}}},\"content\":{{\"slot_id\":\"m.call#ROOM\",\"member\":{{\"id\":\"m{d}\",\"claimed_user_id\":\"@u2:x\",\"claimed_device_id\":\"D\"}},\"sticky_key\":\"k\",\"application\":{{\"type\":\"m.call\"}},\"rtc_transports\":[]}}}}", .{
            self.step, index, self.now_ms, lasts, lasts, self.below(3),
        });
    }

    fn stateEvent(self: *Batch) Error!Text {
        const n = self.below(9);
        return switch (self.below(20)) {
            0, 1, 2 => self.member(try self.user(), ([_]Text{ "join", "join", "leave", "ban", "invite", "knock" })[self.below(6)]),
            3 => self.event("m.room.name", "", try self.print("{{\"name\":\"Room {d}\"}}", .{n})),
            4 => self.event("m.room.name", "", "{}"),
            5 => self.event("m.room.topic", "", try self.print("{{\"topic\":\"Topic {d}\"}}", .{n})),
            6 => self.event("m.room.canonical_alias", "", try self.print("{{\"alias\":\"#a{d}:x\",\"alt_aliases\":[\"#b{d}:x\"]}}", .{ n, n })),
            7 => self.event("m.room.avatar", "", try self.print("{{\"url\":\"mxc://x/room{d}\"}}", .{n})),
            8 => self.event("m.room.power_levels", "", try self.print("{{\"users\":{{\"{s}\":{d},\"@u0:x\":{d}}}}}", .{ try self.user(), n * 20, n * 10 })),
            9 => self.event("m.room.pinned_events", "", try self.print("{{\"pinned\":[\"$p{d}\"]}}", .{n})),
            10 => self.event("m.room.tombstone", "", try self.print("{{\"body\":\"moved\",\"replacement_room\":\"!r{d}:x\"}}", .{n})),
            11 => self.event("m.room.encryption", "", "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}"),
            12 => self.event("im.ponies.room_emotes", if (n < 5) "" else "more", try self.print("{{\"images\":{{\"cat{d}\":{{\"url\":\"mxc://x/cat\"}}}}}}", .{n})),
            13, 14, 15 => self.event("m.space.child", try self.roomId(), if (n < 3) "{}" else try self.print("{{\"via\":[\"x\"],\"order\":\"{d}\",\"suggested\":{}}}", .{ n, self.random.boolean() })),
            16 => self.event("org.matrix.msc3672.beacon_info", "@u1:x", try self.print("{{\"live\":true,\"timeout\":{d},\"org.matrix.msc3488.ts\":{d}}}", .{ n, n })),
            17, 18 => self.event("org.matrix.msc3401.call.member", "@u1:x", if (n < 3) "{}" else try self.print("{{\"application\":\"m.call\",\"call_id\":\"\",\"scope\":\"m.room\",\"device_id\":\"D\",\"expires\":{d},\"focus_active\":{{\"type\":\"livekit\",\"focus_selection\":\"oldest_membership\"}},\"foci_preferred\":[{{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.x\",\"livekit_alias\":\"!r:x\"}}]}}", .{if (n < 6) @as(usize, 80) else 3_600_000})),
            else => self.event("m.rtc.slot", "m.call#ROOM", "{\"application\":{\"type\":\"m.call\"}}"),
        };
    }

    fn accountData(self: *Batch) Error!Text {
        const id = try self.roomId();
        return switch (self.below(6)) {
            0 => self.print("{{\"type\":\"m.push_rules\",\"content\":{{\"global\":{{\"room\":[{{\"rule_id\":\"{s}\",\"default\":false,\"enabled\":true,\"actions\":[]}}]}}}}}}", .{id}),
            1 => self.print("{{\"type\":\"m.push_rules\",\"content\":{{\"global\":{{\"override\":[{{\"rule_id\":\"{s}\",\"default\":false,\"enabled\":true,\"actions\":[],\"conditions\":[{{\"kind\":\"event_match\",\"key\":\"room_id\",\"pattern\":\"{s}\"}}]}}]}}}}}}", .{ id, id }),
            2 => self.print("{{\"type\":\"m.direct\",\"content\":{{\"{s}\":[\"{s}\",\"{s}\"]}}}}", .{ try self.user(), id, try self.roomId() }),
            3 => self.print("{{\"type\":\"m.ignored_user_list\",\"content\":{{\"ignored_users\":{{\"{s}\":{{}}}}}}}}", .{try self.user()}),
            4 => self.print("{{\"type\":\"im.ponies.emote_rooms\",\"content\":{{\"rooms\":{{\"{s}\":{{\"\":{{}}}}}}}}}}", .{id}),
            else => self.print("{{\"type\":\"im.ponies.user_emotes\",\"content\":{{\"images\":{{\"dog{d}\":{{\"url\":\"mxc://x/dog\"}}}}}}}}", .{self.below(9)}),
        };
    }
};
