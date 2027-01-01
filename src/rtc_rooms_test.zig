//! Call rooms and the call in one, against an SFU in memory.
const std = @import("std");
const matrix = @import("matrix");
const contracts = @import("calls/RtcContracts.zig");
const Integration = @import("calls/RtcIntegration.zig");
const RtcKeys = @import("calls/RtcKeys.zig");
const RtcRoom = @import("calls/RtcRoom.zig");
const RtcRoster = @import("calls/RtcRoster.zig");
const RtcSession = @import("calls/RtcSession.zig");
const Speaker = @import("ui/RtcGrid.zig").Speaker;
const Fake = contracts.FakeSfuEngine;
const rtc = contracts.rtc;
const ui = @import("nanoui").ui;
const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const start_ms = 1_000_000;
const focus: rtc.LiveKit = .{ .service_url = "https://jwt.example.org" };

fn eventOf(a: std.mem.Allocator, json: Text) !matrix.Event {
    return matrix.Event.fromValue(try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}));
}

test "rtc_rooms: a call room keeps the access and the parent of its Space, and makes nobody an admin" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try Integration.createRequest(a, .{ .name = "Standup", .access = .spaces, .space_id = "!space:x", .user_id = "@a:x" });
    try expectEqualStrings("{\"type\":\"org.matrix.msc3401.call\"}", request.creation_content.?);
    try expectEqual(.private_chat, request.preset.?);
    var parent = false;
    var restricted = false;
    var slot = false;
    for (request.initial_state) |json| {
        const event = (try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{})).object;
        const kind = event.get("type").?.string;
        const content = event.get("content").?.object;
        if (std.mem.eql(u8, kind, "m.space.parent")) {
            parent = true;
            try expectEqualStrings("!space:x", event.get("state_key").?.string);
            try expectEqualStrings("x", content.get("via").?.array.items[0].string);
        } else if (std.mem.eql(u8, kind, "m.room.join_rules")) {
            restricted = true;
            try expectEqualStrings("restricted", content.get("join_rule").?.string);
            try expectEqualStrings("!space:x", content.get("allow").?.array.items[0].object.get("room_id").?.string);
        } else if (std.mem.eql(u8, kind, "m.rtc.slot")) slot = true else return error.UnexpectedState;
    }
    try expect(parent and restricted and slot);

    const levels = (try std.json.parseFromSliceLeaky(std.json.Value, a, request.power_level_content_override.?, .{})).object;
    // Only the events of a call are open. Nobody gets a higher level.
    try expectEqual(1, levels.count());
    const events = levels.get("events").?.object;
    var iterator = events.iterator();
    while (iterator.next()) |entry| {
        const is_member = std.mem.endsWith(u8, entry.key_ptr.*, ".member");
        try expectEqual(is_member, entry.value_ptr.integer == 0);
    }
    for ([_]Text{ contracts.names.legacy_member_type, contracts.names.member_type }) |kind| try expect(events.contains(kind));
    for ([_]Text{ "m.room.power_levels", "m.room.encryption", "m.room.tombstone", contracts.names.slot_type }) |kind| try expectEqual(100, events.get(kind).?.integer);

    // The other way of the link, from the Space, is the request that every new room makes.
    const everyone = try Integration.createRequest(a, .{ .name = "Lounge", .access = .public, .user_id = "@a:x" });
    try expectEqual(.public_chat, everyone.preset.?);
    try std.testing.expectError(error.NoSpace, Integration.createRequest(a, .{ .name = "x", .access = .spaces, .user_id = "@a:x" }));
}

test "rtc_rooms: a room from the directory has no count until its state is here" {
    try expect(Integration.isCallRoom("org.matrix.msc3401.call"));
    try expect(!Integration.isCallRoom("m.space"));
    try expect(!Integration.isCallRoom(null));
    try expectEqual(null, Integration.directorySummary().participant_count);
    var roster: RtcRoster = .init(gpa);
    defer roster.deinit();
    try expectEqual(null, roster.summary().participant_count);
    // Joined, and nobody is in the call.
    roster.known = true;
    try expectEqual(0, roster.summary().participant_count.?);
}

test "rtc_rooms: old and sticky members are told apart, and a user with more devices counts once" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var roster: RtcRoster = .init(gpa);
    defer roster.deinit();
    const legacy =
        \\{"type":"org.matrix.msc3401.call.member","state_key":"_@a:x_PHONE_m.call","sender":"@a:x","origin_server_ts":1000000,"content":{"application":"m.call","call_id":"","scope":"m.room","device_id":"PHONE","expires":14400000,"foci_preferred":[{"type":"livekit","livekit_service_url":"https://jwt.example.org"}]}}
    ;
    const sticky =
        \\{"type":"m.rtc.member","sender":"@a:x","origin_server_ts":1000000,"sticky":{"duration_ms":3600000},"content":{"slot_id":"m.call#ROOM","sticky_key":"m1","member":{"id":"m1","membership":"join"},"application":{"type":"m.call"},"transports":{"published":[{"type":"m.livekit","url":"wss://sfu.example.org"}]}}}
    ;
    const other =
        \\{"type":"org.matrix.msc3401.call.member","state_key":"_@b:x_PC_m.call","sender":"@b:x","origin_server_ts":1000000,"content":{"application":"m.call","call_id":"","device_id":"PC","expires":60000}}
    ;
    for ([_]Text{ legacy, sticky, other }) |json| try expect(try Integration.ingestEvent(&roster, try eventOf(a, json), start_ms));
    try expect(!try Integration.ingestEvent(&roster, try eventOf(a, "{\"type\":\"m.room.name\",\"state_key\":\"\",\"content\":{}}"), start_ms));
    try expectEqual(2, roster.summary().participant_count.?);
    try expectEqual(3, roster.summary().device_count);
    // Each has the name that its kind of SFU gives it.
    try expectEqualStrings("@a:x:PHONE", roster.match("@a:x:PHONE").?.member_id);
    var buffer: [RtcRoster.identity_len]u8 = undefined;
    try expectEqualStrings("m1", roster.match(RtcRoster.hashedIdentity(&buffer, "@a:x", "m1")).?.member_id);
    try expectEqual(null, roster.match("@a:x:PC"));
    // One device leaves, and the other stays.
    try expect(try Integration.ingestEvent(&roster, try eventOf(a, "{\"type\":\"org.matrix.msc3401.call.member\",\"state_key\":\"_@a:x_PHONE_m.call\",\"sender\":\"@a:x\",\"origin_server_ts\":1000001,\"content\":{}}"), start_ms));
    try expectEqual(2, roster.summary().participant_count.?);
    try expect(try Integration.ingestEvent(&roster, try eventOf(a, "{\"type\":\"m.rtc.member\",\"sender\":\"@a:x\",\"origin_server_ts\":1000002,\"sticky\":{\"duration_ms\":3600000},\"content\":{\"slot_id\":\"m.call#ROOM\",\"sticky_key\":\"m1\",\"member\":{\"id\":\"m1\",\"membership\":\"leave\"}}}"), start_ms + 10));
    try expectEqual(1, roster.summary().participant_count.?);
}

/// A session with an SFU in memory, whose requests this answers by hand.
const Call = struct {
    fake: Fake = .{ .allocator = gpa },
    session: RtcSession = undefined,
    now: u64 = start_ms,

    fn start(self: *Call) void {
        self.session = .init(gpa, io, self.fake.engine(), "@me:x", "DEV");
    }

    fn deinit(self: *Call) void {
        self.session.deinit();
        self.fake.deinit();
    }

    const room: RtcSession.Room = .{ .id = "!r:x", .name = "Standup", .encryption = .none };

    fn take(self: *Call, kind: std.meta.Tag(RtcSession.Task.Job)) !RtcSession.Task {
        var task = try self.session.takeTask(self.now) orelse return error.NoTask;
        errdefer task.deinit();
        try expectEqual(kind, std.meta.activeTag(task.job));
        return task;
    }

    fn found(sticky: bool) !RtcSession.Result {
        const list = try rtc.parseWellKnownFoci(gpa, "{\"org.matrix.msc4143.rtc_foci\":[{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.example.org\"}]}");
        return .{ .discovered = .{ .found = .{ .transports = list, .source = .well_known, .features = .{ .delayed = .stable, .sticky = if (sticky) .stable else null } } } };
    }

    fn credentials() !RtcSession.Result {
        return .{ .authorized = .{ .credentials = .{ .url = try gpa.dupe(u8, "wss://sfu.example.org"), .jwt = try gpa.dupe(u8, "the.jwt") } } };
    }

    fn authorize(self: *Call) !void {
        var task = try self.take(.authorize);
        defer task.deinit();
        self.session.complete(task.id, try credentials(), self.now);
    }

    /// Answers membership requests until none is due.
    fn settle(self: *Call) !void {
        while (try self.session.takeTask(self.now)) |next| {
            var task = next;
            defer task.deinit();
            const op = task.job.membership.op;
            self.session.complete(task.id, .{ .membership = if (op == .schedule) .{ .scheduled = @import("client/RtcMembership.zig").DelayId.from("d1").? } else .ok }, self.now);
        }
    }

    fn connected(self: *Call) !void {
        try self.session.open(room, self.now);
        self.session.join(self.now);
        var task = try self.take(.discover);
        defer task.deinit();
        self.session.complete(task.id, try found(false), self.now);
        try self.authorize();
        try self.settle();
        try self.say(.{ .connection = .{ .session = self.session.media, .state = .connected } });
        try expectEqual(.connected, self.session.machine.state);
    }

    fn say(self: *Call, event: contracts.MediaEngine.Event) !void {
        try self.fake.say(event);
        self.session.update(self.now);
    }

    fn joins(self: *Call, user: Text, device: Text) !void {
        const id = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ user, device });
        defer gpa.free(id);
        try self.session.roster.setState(id, &.{.{ .mode = .legacy_state, .sender = user, .device_id = device, .member_id = id, .slot_id = contracts.names.room_slot, .created_ts = self.now, .expires_ms = std.time.ms_per_hour, .transports = &.{.{ .livekit = focus }} }}, self.now);
    }
};

test "rtc_rooms: a cancelled lobby published nothing, asked for no token and started no media" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.session.open(Call.room, call.now);
    try expectEqual(null, try call.session.takeTask(call.now));
    call.session.cancel(call.now);
    try expectEqual(.idle, call.session.machine.state);
    try expectEqual(null, try call.session.takeTask(call.now + std.time.ms_per_hour));
    // It only asked which devices there are.
    try expectEqual(1, call.fake.commands.items.len);
    try expectEqual(1, call.fake.count(.enumerate));

    // Nor does one that is cancelled right after Join.
    try call.session.open(Call.room, call.now);
    call.session.join(call.now);
    var task = try call.take(.discover);
    defer task.deinit();
    call.session.cancel(call.now);
    call.session.complete(task.id, try Call.found(false), call.now);
    try expectEqual(.idle, call.session.machine.state);
    try expectEqual(null, try call.session.takeTask(call.now + std.time.ms_per_hour));
    try expectEqual(0, call.fake.count(.connect_sfu));
}

test "rtc_rooms: the microphone opens only once both the SFU and the room know this device" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.session.open(Call.room, call.now);
    call.session.join(call.now);
    {
        var task = try call.take(.discover);
        defer task.deinit();
        call.session.complete(task.id, try Call.found(false), call.now);
    }
    try call.authorize();
    try expectEqualStrings("the.jwt", call.fake.token);
    try call.say(.{ .connection = .{ .session = call.session.media, .state = .connected } });
    try expectEqual(.joining, call.session.machine.state);
    try expectEqual(0, call.fake.count(.set_enabled));
    try call.settle();
    try expectEqual(.connected, call.session.machine.state);
    try expect(call.fake.enabled.contains(.microphone));
    try expect(!call.fake.enabled.contains(.camera));
    call.session.setMicrophone(false);
    try expect(!call.fake.enabled.contains(.microphone));

    call.session.leave(call.now);
    // Nobody hears anything any more, even before the room was told.
    try expectEqual(null, call.fake.connected);
    try expectEqual(.leaving, call.session.machine.state);
    try call.settle();
    try expectEqual(.idle, call.session.machine.state);
}

test "rtc_rooms: a kick stops the media at once and cancels the renewals" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.connected();
    var room = Call.room;
    room.in_room = false;
    try call.session.roomChanged(room, call.now);
    try expectEqual(null, call.fake.connected);
    try expect(call.fake.enabled.eql(.empty));
    // In this order: first it is quiet, and then it hangs up.
    const commands = call.fake.commands.items;
    try expectEqual(.disconnect_sfu, commands[commands.len - 1]);
    try expectEqual(.set_enabled, commands[commands.len - 2]);
    try expectEqual(.failed, call.session.machine.state);
    try expectEqual(RtcRoom.Reason.kicked, call.session.machine.reason.?);
    try expectEqual(null, try call.session.takeTask(call.now + std.time.ms_per_hour));
}

test "rtc_rooms: the membership outlives a crash of the helper, and the call comes back" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.connected();
    const first = call.session.media;
    try call.say(.{ .failed = .{ .session = first, .reason = .unavailable } });
    try expectEqual(.reconnecting, call.session.machine.state);
    try expectEqual(.joined, call.session.member.state);
    try call.authorize();
    try expect(call.session.media != first);
    // What the old connection still says is not about this one.
    try call.say(.{ .connection = .{ .session = first, .state = .connected } });
    try expectEqual(.reconnecting, call.session.machine.state);
    try call.say(.{ .connection = .{ .session = call.session.media, .state = .connected } });
    try expectEqual(.connected, call.session.machine.state);
    try expect(call.fake.enabled.contains(.microphone));
    // The delayed leave was put off all the time.
    call.now += 5_000;
    var task = try call.take(.membership);
    defer task.deinit();
    try expectEqual(.restart, std.meta.activeTag(task.job.membership.op));
    call.session.complete(task.id, .{ .membership = .ok }, call.now);

    // A helper that never works is given up, and the room is told.
    var crashes: usize = 0;
    while (call.session.isActive()) : (crashes += 1) {
        try expect(crashes < 10);
        try call.say(.{ .failed = .{ .session = call.session.media, .reason = .unavailable } });
        if (call.session.isActive()) try call.authorize();
    }
    try expectEqual(.leaving, call.session.machine.state);
    try call.settle();
    try expectEqual(RtcRoom.Reason.media_failed, call.session.machine.reason.?);
}

test "rtc_rooms: an encrypted room refuses, and nothing goes out in plain text" {
    try expect(!RtcKeys.canJoin(.encrypted));
    try expect(!RtcKeys.canJoin(.unknown));
    for ([_]RtcKeys.Encryption{ .encrypted, .unknown }) |encryption| {
        var call: Call = .{};
        call.start();
        defer call.deinit();
        var room = Call.room;
        room.encryption = encryption;
        try call.session.open(room, call.now);
        try expectEqualStrings(RtcRoom.Reason.encryption_unavailable.text(), call.session.refusal().?);
        call.session.join(call.now);
        try expectEqual(.preview, call.session.machine.state);
        try expectEqual(null, try call.session.takeTask(call.now + std.time.ms_per_hour));
        try expectEqual(0, call.fake.count(.connect_sfu));
    }
    // One that turns encryption on ends the call.
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.connected();
    var room = Call.room;
    room.encryption = .encrypted;
    try call.session.roomChanged(room, call.now);
    try expectEqual(null, call.fake.connected);
    try call.settle();
    try expectEqual(.failed, call.session.machine.state);
}

test "rtc_rooms: a stranger on the SFU is reported, and nothing of them is received" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.connected();
    const session = call.session.media;
    try call.joins("@b:x", "PC");
    for ([_]struct { Text, u64 }{ .{ "@b:x:PC", 1 }, .{ "@evil:y:PC", 2 } }) |who| {
        try call.say(.{ .track_added = .{ .session = session, .track = who[1], .kind = .microphone, .participant = who[0] } });
    }
    try expect(call.fake.sends("@b:x:PC", .microphone));
    try expect(!call.fake.sends("@evil:y:PC", .microphone));
    // The sync may only be late.
    try expect(!call.session.hasStranger(call.now));
    const at = call.session.nextDeadline().?;
    try expect(at <= call.now + 3_000);
    call.now += 3_000;
    call.session.update(call.now);
    try expect(call.session.hasStranger(call.now));
    try expect(!call.fake.sends("@evil:y:PC", .microphone));
    // Whoever leaves the call of the room is not heard any more, whatever the SFU says.
    try call.session.roster.setState("@b:x:PC", &.{}, call.now);
    call.session.update(call.now);
    try expect(!call.fake.sends("@b:x:PC", .microphone));
}

test "rtc_rooms: signing out cancels every timer and leaves no token behind" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.connected();
    try expect(call.session.nextDeadline() != null);
    // A token is on its way while the user signs out.
    try call.say(.{ .failed = .{ .session = call.session.media, .reason = .unavailable } });
    var task = try call.take(.authorize);
    defer task.deinit();
    call.session.signOut(call.now);
    var memory: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    // The session frees with its own allocator, so this looks at the same path with a memory it can read.
    var late: RtcSession.Result = .{ .authorized = .{ .credentials = .{ .url = try fixed.allocator().dupe(u8, "wss://x"), .jwt = try fixed.allocator().dupe(u8, "the.jwt") } } };
    late.deinit(fixed.allocator());
    try expect(std.mem.find(u8, &memory, "the.jwt") == null);
    call.session.complete(task.id, try Call.credentials(), call.now);
    try expectEqual(0, call.fake.token.len);
    try expectEqual(null, call.fake.connected);
    try expectEqual(null, call.session.member.nextDeadline());
    try expectEqual(null, call.session.machine.nextDeadline());
    try expectEqual(null, try call.session.takeTask(call.now + std.time.ms_per_day));
    try expectEqual(1, call.fake.count(.connect_sfu));
}

test "rtc_rooms: a sticky member that the server ended comes back under a new name" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    var room = Call.room;
    room.slot = .{ .id = contracts.names.room_slot, .application = "m.call" };
    try call.session.open(room, call.now);
    call.session.join(call.now);
    {
        var task = try call.take(.discover);
        defer task.deinit();
        call.session.complete(task.id, try Call.found(true), call.now);
    }
    try expectEqual(.sticky, call.session.mode);
    try call.authorize();
    try call.settle();
    try call.say(.{ .connection = .{ .session = call.session.media, .state = .connected } });
    const first = try gpa.dupe(u8, call.session.member_id.?);
    defer gpa.free(first);
    // The computer slept, and the delayed leave went out.
    call.now += 60_000;
    {
        var task = try call.take(.membership);
        defer task.deinit();
        call.session.complete(task.id, .{ .membership = .gone }, call.now);
    }
    try expectEqual(.reconnecting, call.session.machine.state);
    {
        var task = try call.take(.authorize);
        defer task.deinit();
        try expect(!std.mem.eql(u8, first, task.job.authorize.member_id));
        call.session.complete(task.id, try Call.credentials(), call.now);
    }
    try call.settle();
    try call.say(.{ .connection = .{ .session = call.session.media, .state = .connected } });
    try expectEqual(.connected, call.session.machine.state);
}

test "rtc_rooms: rejoining a call after leaving allocates a member name and connects again" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.connected();
    call.session.leave(call.now);
    try call.settle();
    try expectEqual(.idle, call.session.machine.state);

    try call.session.open(Call.room, call.now);
    call.session.join(call.now);
    {
        var task = try call.take(.discover);
        defer task.deinit();
        call.session.complete(task.id, try Call.found(false), call.now);
    }
    try call.authorize();
    try call.settle();
    try call.say(.{ .connection = .{ .session = call.session.media, .state = .connected } });
    try expectEqual(.connected, call.session.machine.state);
}

test "rtc_rooms: the older member with a server that the homeserver offers decides, and no other does" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.session.open(Call.room, call.now);
    try call.session.roster.setState("k", &.{.{ .mode = .legacy_state, .sender = "@b:y", .device_id = "PC", .member_id = "@b:y:PC", .slot_id = contracts.names.room_slot, .created_ts = 1, .expires_ms = 2 * start_ms, .transports = &.{.{ .livekit = .{ .service_url = "https://jwt.stranger.example" } }} }}, call.now);
    call.session.join(call.now);
    {
        var task = try call.take(.discover);
        defer task.deinit();
        call.session.complete(task.id, try Call.found(false), call.now);
    }
    var task = try call.take(.authorize);
    defer task.deinit();
    try expectEqualStrings(focus.service_url.?, task.job.authorize.transport.service_url.?);
    // The user learns that they cannot hear each other.
    try expectEqual(1, call.session.elsewhere());
}

test "rtc_rooms: the mark of who speaks does not jump" {
    var speaker: Speaker = .{};
    try expectEqual(1, speaker.update(1, 0).?);
    try expectEqual(1, speaker.update(2, 100).?); // A cough.
    try expectEqual(1, speaker.update(1, 300).?);
    try expectEqual(1, speaker.update(null, 1_000).?); // A breath.
    try expectEqual(1, speaker.update(2, 1_100).?);
    try expectEqual(2, speaker.update(2, 1_900).?);
    try expectEqual(null, speaker.update(null, 3_900));
}

/// A sync with the state of `!r:x`, where `@me:x` is.
fn syncState(store: *matrix.SyncStore, state: Text) !void {
    const body = try std.fmt.allocPrint(gpa, "{{\"next_batch\":\"s1\",\"rooms\":{{\"join\":{{\"!r:x\":{{\"state\":{{\"events\":[{s}]}}}}}}}}}}", .{state});
    defer gpa.free(body);
    const doc = try matrix.sync.parseBatch(gpa, body);
    defer doc.deinit();
    var changes = try store.apply(null, &doc.value);
    changes.deinit();
}

const create_state = "{\"type\":\"m.room.create\",\"state_key\":\"\",\"sender\":\"@boss:x\",\"event_id\":\"$c\",\"content\":{\"room_version\":\"11\",\"type\":\"org.matrix.msc3401.call\"}}," ++
    "{\"type\":\"m.room.member\",\"state_key\":\"@me:x\",\"sender\":\"@me:x\",\"event_id\":\"$m\",\"content\":{\"membership\":\"join\"}}";

test "rtc_rooms: only those who may send the membership can join" {
    const Case = struct { ?Text, bool };
    for ([_]Case{
        .{ null, true },
        .{ "{}", false },
        .{ "{\"users\":{\"@me:x\":50}}", true },
        .{ "{\"events\":{\"org.matrix.msc3401.call.member\":0}}", true },
        .{ "{\"events\":{\"org.matrix.msc3401.call.member\":51},\"users\":{\"@me:x\":50}}", false },
        .{ "{\"state_default\":0}", true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0] orelse "none"});
        var store: matrix.SyncStore = .init(gpa);
        defer store.deinit();
        const levels = if (case[0]) |content| try std.fmt.allocPrint(gpa, ",{{\"type\":\"m.room.power_levels\",\"state_key\":\"\",\"sender\":\"@boss:x\",\"event_id\":\"$p\",\"content\":{s}}}", .{content}) else try gpa.dupe(u8, "");
        defer gpa.free(levels);
        const state = try std.mem.concat(gpa, u8, &.{ create_state, levels });
        defer gpa.free(state);
        try syncState(&store, state);
        try expectEqual(case[1], try Integration.canTakePart(store.room("!r:x").?, "@me:x", "DEV"));
    }
}

test "rtc_rooms: a sync gives the slot, who is in the call and when that ends" {
    var store: matrix.SyncStore = .init(gpa);
    defer store.deinit();
    try syncState(&store, create_state ++
        ",{\"type\":\"m.rtc.slot\",\"state_key\":\"m.call#ROOM\",\"sender\":\"@boss:x\",\"event_id\":\"$s\",\"content\":{}}" ++
        ",{\"type\":\"org.matrix.msc3401.call.member\",\"state_key\":\"_@bob:x_D_m.call\",\"sender\":\"@bob:x\",\"event_id\":\"$b\",\"origin_server_ts\":1000000,\"content\":" ++
        "{\"application\":\"m.call\",\"call_id\":\"\",\"scope\":\"m.room\",\"device_id\":\"D\",\"expires\":60000,\"focus_active\":{\"type\":\"livekit\",\"focus_selection\":\"oldest_membership\"},\"foci_preferred\":[{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.example.org\",\"livekit_alias\":\"!r:x\"}]}}");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const state, const summary = try Integration.readState(arena.allocator(), store.room("!r:x").?, "@me:x", "DEV", start_ms);
    try expectEqual(1, summary.participant_count.?);
    try expectEqual(1_060_000, state.ends_ms.?);
    try expect(state.slot != null and state.slot.?.application == null);
    const later = try Integration.readState(arena.allocator(), store.room("!r:x").?, "@me:x", "DEV", 1_060_001);
    try expectEqual(0, later[1].participant_count.?);
    try expectEqual(null, later[0].ends_ms);
}

// The whole app

const App = @import("moderation_test.zig").App;
const lastBody = @import("moderation_test.zig").lastBody;
const alice = "@alice:matrix.test";
const space = "!space:matrix.test";

pub fn addRoom(app: anytype, id: Text, encrypted: bool, create: Text, name: Text) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = id, .encrypted = encrypted, .members = &.{alice} });
    }
    try app.hub.setState(id, "m.room.create", "", alice, create);
    try app.hub.setState(id, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(id, "m.room.power_levels", "", alice, "{\"users\":{\"" ++ alice ++ "\":100}}");
    try app.hub.setState(id, "m.room.name", "", alice, name);
}

fn elementOf(app: *App, label: Text) !?ui.access.Element {
    var found: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&app.tester.ctx, app.tester.ctx.alloc(), &found);
    for (found.items) |element| if (std.mem.eql(u8, element.label, label)) return element;
    return null;
}

fn waitFor(app: *App, label: Text) !ui.access.Element {
    for (0..4000) |_| {
        app.frame();
        if (try elementOf(app, label)) |element| return element;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("missing label: {s}\n", .{label});
    return error.Timeout;
}

fn press(app: *App, label: Text) !void {
    const rect = (try waitFor(app, label)).rect;
    app.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    app.frame();
}

/// Whether some label begins with the name and says that it is a call room.
fn hasCallRow(app: *App, name: Text) !bool {
    var found: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&app.tester.ctx, app.tester.ctx.alloc(), &found);
    for (found.items) |element| {
        if (std.mem.find(u8, element.label, name) != null and std.mem.find(u8, element.label, ", Voice and video room") != null) return true;
    }
    return false;
}

fn waitCallRow(app: *App, name: Text) !void {
    for (0..4000) |_| {
        app.frame();
        if (try hasCallRow(app, name)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "rtc_rooms: the menu of a Space creates a call room, which every list marks and whose lobby opens" {
    var fake: Fake = .{ .allocator = gpa };
    defer fake.deinit();
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.calls.opener = .{ .ctx = &fake, .open = Fake.open };
    ws.side_panel_open = false;
    try addRoom(&app, space, false, "{\"room_version\":\"11\",\"type\":\"m.space\"}", "{\"name\":\"Garden\"}");
    try press(&app, "Garden");
    try press(&app, "Create or join a room");
    try app.click("New voice and video room in this Space");
    try app.waitText("New voice and video room in Garden");
    try expect(app.tester.containsText("not end-to-end encrypted yet"));
    try expect(!app.tester.hasText("Enable end-to-end encryption"));
    app.tester.typeText("Standup");
    app.frame();
    try app.click("Create in this Space");
    for (0..4000) |_| {
        app.frame();
        if (!ws.create.is_open and ws.create.linking == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    const body = try lastBody(&app.hub, "createRoom");
    for ([_]Text{ "org.matrix.msc3401.call\"}", "\"join_rule\":\"restricted\"", "m.space.parent", space, "org.matrix.msc3401.call.member" }) |part| {
        errdefer std.debug.print("{s}\n", .{part});
        try expect(std.mem.find(u8, body, part) != null);
    }
    try expect(std.mem.find(u8, body, "\"type\":\"m.room.encryption\"") == null);
    try expectEqual(1, app.hub.count("PUT /_matrix/client/v3/rooms/%21space%3Amatrix.test/state/m.space.child/"));

    try waitCallRow(&app, "Standup");
    try expect(ws.show_messages and !ws.calls.is_lent);
    try press(&app, "Show the call");
    const join = try waitFor(&app, "Join");
    try expect(join.enabled);
    try expect(app.tester.hasText("Nobody is in the call"));
    try waitCallRow(&app, "Standup");
    try expect(!fake.previewing and fake.count(.connect_sfu) == 0);
    try expectEqual(0, app.hub.count("call.member"));
    try expect(ws.calls.is_lent);
    // Nobody can call one person from here.
    try expectEqual(null, try elementOf(&app, "Start a voice call"));

    // Cancel shows the messages, and the engine is free again.
    try press(&app, "Cancel");
    _ = try waitFor(&app, "Show the call");
    try expect(!ws.calls.is_lent and ws.rtc.?.session.machine.state == .idle);
    try expectEqual(null, try elementOf(&app, "Join"));
    try press(&app, "Show the call");
    _ = try waitFor(&app, "Join");

    ws.main_view = .home;
    app.frame();
    try expect(!ws.calls.is_lent);
    try waitCallRow(&app, "Standup");
    ws.main_view = .space_overview;
    try waitCallRow(&app, "Standup");
    // At rest there is nothing to wait for.
    try expectEqual(.idle, ws.rtc.?.session.machine.state);
}

test "rtc_rooms: a connected voice room shows the roster beside chat and can reopen the grid" {
    var fake: Fake = .{ .allocator = gpa };
    defer fake.deinit();
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.calls.opener = .{ .ctx = &fake, .open = Fake.open };
    ws.side_panel_open = false;
    const other = "!other:matrix.test";
    try addRoom(&app, other, false, "{\"room_version\":\"11\"}", "{\"name\":\"Other\"}");
    const id = "!voice:matrix.test";
    try addRoom(&app, id, false, "{\"room_version\":\"11\",\"type\":\"org.matrix.msc3401.call\"}", "{\"name\":\"Standup\"}");
    try waitCallRow(&app, "Standup");
    try app.open(id);
    try press(&app, "Show the call");
    _ = try waitFor(&app, "Join");
    // Simulate the connection without a live call server.
    ws.rtc.?.session.machine.state = .connected;
    app.frame();
    try expect(ws.show_messages and app.tester.hasText("Invite to voice"));
    try expect(app.tester.hasText("0:00"));
    try press(&app, "Show the call");
    app.frame();
    try expect(!ws.show_messages);
    try app.open(other);
    try press(&app, "Return to the call in Standup, Nobody is in the call");
    try expect(!ws.show_messages and std.mem.eql(u8, id, ws.selected.?));
    ws.settings.compact_sidebar = true;
    app.frame();
    try expect(app.tester.hasText("0:00"));
    try press(&app, "Invite to voice");
    try expect(std.mem.eql(u8, id, ws.invite.room.?));
}

test "rtc_rooms: voice roster participants open profile on click and support local mute/unmute from context menu" {
    var fake: Fake = .{ .allocator = gpa };
    defer fake.deinit();
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.calls.opener = .{ .ctx = &fake, .open = Fake.open };
    ws.side_panel_open = false;
    const other = "!other:matrix.test";
    const bob = "@bob:matrix.test";
    try addRoom(&app, other, false, "{\"room_version\":\"11\"}", "{\"name\":\"Other\"}");
    const id = "!voice:matrix.test";
    try addRoom(&app, id, false, "{\"room_version\":\"11\",\"type\":\"org.matrix.msc3401.call\"}", "{\"name\":\"Standup\"}");
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        const of = &app.hub.rooms.items[app.hub.rooms.items.len - 1];
        of.members = try std.mem.concat(app.hub.arena.allocator(), Text, &.{ of.members, &.{bob} });
    }
    try app.hub.setState(id, "m.room.member", bob, bob, "{\"membership\":\"join\"}");
    try app.hub.setState(id, "m.room.power_levels", "", alice, "{\"users\":{\"@alice:matrix.test\":100,\"@bob:matrix.test\":0},\"kick\":50,\"ban\":50}");
    try app.hub.setState(other, "m.room.power_levels", "", alice, "{\"users\":{\"@alice:matrix.test\":0},\"kick\":50,\"ban\":50}");
    try waitCallRow(&app, "Standup");
    try app.open(id);
    try press(&app, "Show the call");
    _ = try waitFor(&app, "Join");

    // Simulate a connected session with Bob present in the voice roster.
    const session = &ws.rtc.?.session;
    session.machine.state = .connected;
    try session.participants.append(session.allocator, .{
        .identity = try session.allocator.dupe(u8, "@bob:matrix.test:DEV"),
        .user_id = try session.allocator.dupe(u8, bob),
        .seen_ms = 0,
    });
    session.participants.items[0].tracks.set(.microphone, 1);
    app.frame();

    // Switch to another room (where Alice has no kick/ban power) so we prove voice roster actions
    // use the voice room's permissions and composer eligibility.
    try app.open(other);
    app.frame();

    // Right-click Bob in the voice roster -> voice room's Kick/Ban/Mention are available, plus Mute for me.
    const bob_row = (try waitFor(&app, "bob")).rect;
    t.secondaryClick(bob_row.x + 8, bob_row.y + 8);
    app.frame();
    _ = try waitFor(&app, "Remove from room…");
    _ = try waitFor(&app, "Ban…");
    _ = try waitFor(&app, "Mention");
    try press(&app, "Mute for me");
    try expect(session.isPeerMuted(bob));
    _ = try waitFor(&app, "bob, muted for you");

    const bob_muted = (try waitFor(&app, "bob, muted for you")).rect;
    t.secondaryClick(bob_muted.x + 8, bob_muted.y + 8);
    app.frame();
    try press(&app, "Unmute for me");
    try expect(!session.isPeerMuted(bob));

    // Mention from the voice roster while another room is selected switches to the voice room's chat composer.
    const bob_mention = (try waitFor(&app, "bob")).rect;
    t.secondaryClick(bob_mention.x + 8, bob_mention.y + 8);
    app.frame();
    try press(&app, "Mention");
    app.frame();
    app.frame();
    try expectEqualStrings(id, ws.selected.?);
    try expectEqualStrings("@bob:matrix.test ", ws.drafts.get(id).?.buffer.text());

    // Mention from the voice roster while that voice room is already selected but hidden behind
    // Space Overview restores the timeline and room pane.
    ws.main_view = .space_overview;
    ws.show_room = false;
    app.frame();
    const bob_overview = (try waitFor(&app, "bob")).rect;
    t.secondaryClick(bob_overview.x + 8, bob_overview.y + 8);
    app.frame();
    try press(&app, "Mention");
    app.frame();
    try expect(ws.main_view == .timeline and ws.show_room);

    // Switch back to Other and test self mic mute and left-click profile card.
    try app.open(other);
    app.frame();
    try expect(session.microphone);
    const me_row = (try waitFor(&app, "alice")).rect;
    t.secondaryClick(me_row.x + 8, me_row.y + 8);
    app.frame();
    try press(&app, "Mute microphone");
    try expect(!session.microphone);

    // Left-click Bob in the voice roster switches to the voice room and opens Bob's moderation/profile card.
    const bob_click = (try waitFor(&app, "bob")).rect;
    t.click(bob_click.x + 8, bob_click.y + 8);
    app.frame();
    app.frame();
    try expectEqualStrings(id, ws.selected.?);
    try expectEqualStrings(bob, ws.moderation.member.?);
}

test "rtc_rooms: any room of three can have a call, and shows one that others began" {
    var fake: Fake = .{ .allocator = gpa };
    defer fake.deinit();
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.calls.opener = .{ .ctx = &fake, .open = Fake.open };
    ws.side_panel_open = false;
    const team = "!team:matrix.test";
    try addRoom(&app, team, false, "{\"room_version\":\"11\"}", "{\"name\":\"Team\"}");
    for ([_]Text{ "@bob:matrix.test", "@carol:matrix.test" }) |user| {
        {
            app.hub.mutex.lockUncancelable(io);
            defer app.hub.mutex.unlock(io);
            const of = &app.hub.rooms.items[app.hub.rooms.items.len - 1];
            of.members = try std.mem.concat(app.hub.arena.allocator(), Text, &.{ of.members, &.{user} });
        }
        try app.hub.setState(team, "m.room.member", user, user, "{\"membership\":\"join\"}");
    }
    try app.waitText("Team");
    try app.open(team);
    // While only two are known, the same button calls the other one directly.
    try app.waitText("3 members");
    // The messages come first, and the lobby only on request, with the camera as asked for.
    try press(&app, "Start a video call");
    _ = try waitFor(&app, "Join");
    try expect(ws.rtc.?.session.camera and ws.calls.is_lent);
    try press(&app, "Show the messages");
    app.frame();
    try expect(try elementOf(&app, "Join") == null and !ws.calls.is_lent);
    try press(&app, "Start a voice call");
    _ = try waitFor(&app, "Join");
    try expect(!ws.rtc.?.session.camera);
    try press(&app, "Cancel");
    _ = try waitFor(&app, "Start a voice call");
    try expect(!try hasCallRow(&app, "Team"));
    try expectEqual(0, app.hub.count("call.member") + app.hub.count("/send/m.call"));

    const member = "_@bob:matrix.test_D_m.call";
    app.hub.state_ts = std.Io.Clock.real.now(io).toMilliseconds();
    try app.hub.setState(team, "org.matrix.msc3401.call.member", member, "@bob:matrix.test", "{\"application\":\"m.call\",\"call_id\":\"\",\"scope\":\"m.room\",\"device_id\":\"D\",\"expires\":7200000,\"focus_active\":{\"type\":\"livekit\",\"focus_selection\":\"oldest_membership\"},\"foci_preferred\":[{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.example.org\",\"livekit_alias\":\"!team:matrix.test\"}]}");
    try app.waitText("1 in the call");
    try expect(!try hasCallRow(&app, "Team"));
    try press(&app, "Show the call");
    _ = try waitFor(&app, "Join");
    try press(&app, "Cancel");
    _ = try waitFor(&app, "Show the call");
    try app.hub.setState(team, "org.matrix.msc3401.call.member", member, "@bob:matrix.test", "{}");
    for (0..4000) |_| {
        app.frame();
        if (try elementOf(&app, "Show the call") == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
}

test "rtc_rooms: without a way to an SFU the call says so, and the room hears nothing" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.session.open(Call.room, call.now);
    call.session.join(call.now);
    var task = try call.take(.discover);
    defer task.deinit();
    call.session.complete(task.id, try Call.found(false), call.now);
    call.fake.fault = error.Unavailable;
    try call.authorize();
    try expectEqual(.failed, call.session.machine.state);
    try expectEqual(.no_media, call.session.machine.reason.?);
    try expect(try call.session.takeTask(call.now) == null);
}

test "rtc_rooms: a helper that never had WebRTC is not asked again and again" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.session.open(Call.room, call.now);
    call.session.join(call.now);
    var task = try call.take(.discover);
    defer task.deinit();
    call.session.complete(task.id, try Call.found(false), call.now);
    try call.authorize();
    try call.say(.{ .failed = .{ .session = call.session.media, .reason = .unavailable } });
    try expect(!call.session.isActive());
    try call.settle();
    try expectEqual(.failed, call.session.machine.state);
    try expectEqual(.no_media, call.session.machine.reason.?);
}

test "rtc_rooms: a missing camera ends the preview, and a missing microphone does not" {
    var call: Call = .{};
    call.start();
    defer call.deinit();
    try call.session.open(Call.room, call.now);
    call.session.setPreview(true);
    try call.say(.{ .permission_denied = .{ .session = 0, .kind = .microphone } });
    try expect(call.session.preview and call.fake.previewing);
    try call.say(.{ .permission_denied = .{ .session = 0, .kind = .camera } });
    try expect(!call.session.preview and !call.fake.previewing and call.session.notice != null);
}

test "rtc_rooms: an encrypted call room refuses in both languages, and signing out leaves nothing behind" {
    var fake: Fake = .{ .allocator = gpa };
    defer fake.deinit();
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.calls.opener = .{ .ctx = &fake, .open = Fake.open };
    ws.side_panel_open = false;
    const secret = "!secret:matrix.test";
    const open_room = "!open:matrix.test";
    const create = "{\"room_version\":\"11\",\"type\":\"org.matrix.msc3401.call\"}";
    try addRoom(&app, secret, true, create, "{\"name\":\"Vault\"}");
    try app.hub.setState(secret, "m.room.encryption", "", alice, "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}");
    try addRoom(&app, open_room, false, create, "{\"name\":\"Standup\"}");
    try waitCallRow(&app, "Vault");
    try waitCallRow(&app, "Standup");
    for (0..4000) |_| {
        app.frame();
        const is_known = for (ws.worker.rooms.items) |room| {
            if (std.mem.eql(u8, room.id, secret)) break room.encrypted;
        } else false;
        if (is_known) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    ws.settings.calls.open_voice_view = true;
    try app.open(secret);
    const texts = [_][3]Text{
        .{ "Join", "Calls in encrypted rooms are not available yet. Zatrix does not join them without end-to-end encryption.", "Cancel" },
        .{ "Entra", "Le chiamate nelle stanze cifrate non sono ancora disponibili. Zatrix non vi partecipa senza crittografia end-to-end.", "Annulla" },
    };
    for (texts, [_]bool{ false, true }) |text, is_italian| for ([_]f32{ 1160, 375 }) |width| {
        ws.settings.language = if (is_italian) .it else .en;
        ws.show_room = true;
        app.tester.resize(width, 800);
        const join = try waitFor(&app, text[0]);
        try expect(!join.enabled);
        try expect(app.tester.containsText(text[1]));
        try press(&app, text[0]);
        try expectEqual(.preview, ws.rtc.?.session.machine.state);
        try expect(fake.count(.connect_sfu) == 0 and !fake.previewing);
    };
    try expectEqual(0, app.hub.count("call.member") + app.hub.count("rtc/transports"));
    ws.settings.language = .en;
    app.tester.resize(1160, 900);

    // With a picture of the own camera on the screen.
    try app.open(open_room);
    try press(&app, "Show what my camera sees (only to me)");
    try fake.say(.{ .track_added = .{ .session = 0, .track = 9, .kind = .camera, .is_local = true } });
    app.frame();
    app.frame();
    try expect(fake.leases() > 0);
    ws.sign_out.scope = .device;
    app.frame();
    for (0..4000) |_| {
        if (!app.tester.hasText("Still checking your devices and your key backup…")) break;
        app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try app.tester.clickText(if (app.tester.hasText("Sign out anyway")) "Sign out anyway" else "Sign out");
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.state.session == null and app.state.pending == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expect(app.state.session == null and ws.rtc == null and !ws.calls.is_lent and ws.calls.engine == null);
    try expectEqual(0, fake.leases());
    try expect(!fake.previewing);
}
