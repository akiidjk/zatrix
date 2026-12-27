//! Joining, staying in and leaving a call, as the room sees it.
const std = @import("std");
const matrix = @import("matrix");
const contracts = @import("calls/RtcContracts.zig");
const RtcMembership = @import("client/RtcMembership.zig");
const RtcRoster = @import("calls/RtcRoster.zig");
const TestServer = @import("session.zig").TestServer;
const Op = RtcMembership.Op;
const Answer = RtcMembership.Answer;
const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Text = []const u8;
const Tag = std.meta.Tag(Op);

fn idOf(text: Text) RtcMembership.DelayId {
    return RtcMembership.DelayId.from(text).?;
}

/// Expects this request to be due, and answers it.
fn step(m: *RtcMembership, kind: Tag, answer: Answer, now: u64) !Op {
    const op = m.next(now) orelse return error.NothingDue;
    try expectEqual(kind, std.meta.activeTag(op));
    try expectEqual(null, m.next(now)); // One at a time.
    m.complete(op, answer, now);
    return op;
}

fn joinedLegacy() !RtcMembership {
    var m: RtcMembership = .init(.legacy_state, true, .{});
    m.join(0);
    const scheduled = try step(&m, .schedule, .{ .scheduled = idOf("d1") }, 0);
    try expectEqual(20_000, scheduled.schedule.delay_ms);
    _ = try step(&m, .join, .ok, 0);
    return m;
}

test "rtc_membership: the delayed leave comes before the older join, and is checked right after it" {
    var m = try joinedLegacy();
    try expectEqual(.joined, m.state);
    // The new state cancelled the leave on the server, so there is another one without a wait.
    _ = try step(&m, .restart, .gone, 1);
    _ = try step(&m, .schedule, .{ .scheduled = idOf("d2") }, 1);
    try expectEqual(5_001, m.nextDeadline().?);
    const restarted = try step(&m, .restart, .ok, 5_001);
    try std.testing.expectEqualStrings("d2", restarted.restart.text());
    try expectEqual(null, m.next(5_002));
}

test "rtc_membership: a delayed leave that went out is replaced, and the device joins again" {
    var m = try joinedLegacy();
    _ = try step(&m, .restart, .ok, 0);
    // The computer slept.
    _ = try step(&m, .restart, .gone, 60_000);
    _ = try step(&m, .schedule, .{ .scheduled = idOf("d2") }, 60_000);
    _ = try step(&m, .join, .ok, 60_000);
    try expectEqual(.joined, m.state);
}

test "rtc_membership: delayed leaves that keep vanishing are given up for a short life" {
    var m = try joinedLegacy();
    var now: u64 = 0;
    var schedules: usize = 0;
    const last = while (true) {
        now = m.nextDeadline().?;
        try expect(now < 60_000);
        const op = m.next(now).?;
        switch (op) {
            .restart => m.complete(op, .gone, now),
            .schedule => {
                schedules += 1;
                m.complete(op, .{ .scheduled = idOf("d") }, now);
            },
            .join => |join| if (join.expires_ms <= 15 * std.time.ms_per_min) break op else m.complete(op, .ok, now),
            else => return error.UnexpectedRequest,
        }
    };
    try expect(schedules <= 5);
    m.complete(last, .ok, now);
    try expectEqual(.joined, m.state);
    try expectEqual(now + 5 * std.time.ms_per_min, m.nextDeadline().?);
}

test "rtc_membership: without delayed events the membership ends soon by itself, and is renewed" {
    var m: RtcMembership = .init(.legacy_state, false, .{});
    m.join(1_000);
    const first = try step(&m, .join, .ok, 1_000);
    try expectEqual(10 * std.time.ms_per_min, first.join.expires_ms);
    const half = 5 * std.time.ms_per_min;
    try expectEqual(null, m.next(1_000 + half - 1));
    m.created_ts = 1_000;
    const second = try step(&m, .join, .ok, 1_000 + half);
    // It counts from the first join, so the end moves on.
    try expectEqual(1_000, second.join.created_ts.?);
    try expectEqual(15 * std.time.ms_per_min, second.join.expires_ms);

    // The same once the server says that it has none.
    var refused: RtcMembership = .init(.legacy_state, true, .{});
    refused.join(0);
    _ = try step(&refused, .schedule, .unsupported, 0);
    const short = try step(&refused, .join, .ok, 0);
    try expectEqual(10 * std.time.ms_per_min, short.join.expires_ms);
    try expectEqual(null, refused.next(1));
}

test "rtc_membership: the delay and the restarts fit what the server allows" {
    var m: RtcMembership = .init(.legacy_state, true, .{});
    m.join(0);
    _ = try step(&m, .schedule, .{ .too_long = 9_000 }, 0);
    const shorter = try step(&m, .schedule, .{ .scheduled = idOf("d1") }, 0);
    try expectEqual(9_000, shorter.schedule.delay_ms);
    _ = try step(&m, .join, .ok, 0);
    _ = try step(&m, .restart, .ok, 0);
    try expectEqual(3_000, m.nextDeadline().?);
    _ = try step(&m, .restart, .{ .rate_limited = 4_000 }, 3_000);
    try expectEqual(7_000, m.nextDeadline().?);

    // A server that never says how much is asked for less and less, but not for ever.
    var silent: RtcMembership = .init(.legacy_state, true, .{});
    silent.join(0);
    var tries: usize = 0;
    while (silent.next(0)) |op| : (tries += 1) {
        try expect(tries < 8);
        if (op == .join) break;
        silent.complete(op, .{ .too_long = null }, 0);
    }
    try expect(!silent.has_delayed);
}

test "rtc_membership: a sticky member joins first, and gets a new name after its leave went out" {
    var m: RtcMembership = .init(.sticky, true, .{});
    m.join(0);
    _ = try step(&m, .join, .ok, 0);
    _ = try step(&m, .schedule, .{ .scheduled = idOf("d1") }, 0);
    _ = try step(&m, .restart, .ok, 5_000);
    // Renewed long before the server forgets it, and the restarts go on.
    var now: u64 = 5_000;
    const renewed = while (true) {
        now = m.nextDeadline().?;
        const op = m.next(now).?;
        m.complete(op, .ok, now);
        if (op == .join) break now;
    };
    try expect(renewed <= 30 * std.time.ms_per_min);
    _ = try step(&m, .restart, .gone, renewed + 60_000);
    try expectEqual(.lost, m.state);
    try expectEqual(null, m.nextDeadline());
}

test "rtc_membership: leaving sends the leave that waits, and falls back to one of its own" {
    var m = try joinedLegacy();
    m.leave(10);
    _ = try step(&m, .send_delayed, .ok, 10);
    try expectEqual(.left, m.state);
    try expectEqual(null, m.nextDeadline());

    var gone = try joinedLegacy();
    gone.leave(10);
    _ = try step(&gone, .send_delayed, .gone, 10);
    _ = try step(&gone, .leave, .ok, 10);
    try expectEqual(.left, gone.state);

    // Before the join there is only the delayed leave to take back.
    var early: RtcMembership = .init(.legacy_state, true, .{});
    early.join(0);
    const op = early.next(0).?;
    early.leave(1);
    try expectEqual(null, early.next(1));
    early.complete(op, .{ .scheduled = idOf("d1") }, 2);
    _ = try step(&early, .cancel, .ok, 2);
    try expectEqual(.left, early.state);

    // Nobody answers. What waits on the server does it.
    var alone = try joinedLegacy();
    alone.leave(0);
    var tries: usize = 0;
    while (alone.nextDeadline()) |at| : (tries += 1) {
        try expect(tries < 10);
        alone.complete(alone.next(at).?, .network, at);
    }
    try expectEqual(.left, alone.state);
}

test "rtc_membership: abandoning cancels every timer" {
    var m = try joinedLegacy();
    try expect(m.nextDeadline() != null);
    m.abandon();
    try expectEqual(null, m.nextDeadline());
    try expectEqual(.idle, m.state);
}

fn sticky(sender: Text, id: Text, sent: u64, duration: u64) contracts.rtc.Membership {
    return .{ .mode = .sticky, .sender = sender, .device_id = null, .member_id = id, .slot_id = "m.call#ROOM", .created_ts = sent, .expires_ms = duration, .transports = &.{} };
}

test "rtc_membership: sticky members outlast a limited timeline and a restart, and nobody comes back" {
    var roster: RtcRoster = .init(gpa);
    defer roster.deinit();
    try roster.ingest(sticky("@a:x", "one", 0, 60_000), 0);
    try roster.ingest(sticky("@b:x", "two", 0, 30_000), 0);
    // A limited timeline has no word about them, so they stay.
    try expect(!roster.expire(29_999));
    try expectEqual(2, roster.summary().participant_count.?);
    // No sync is needed for the end.
    try expectEqual(30_000, roster.nextExpiry().?);
    try expect(roster.expire(30_000));
    try expectEqual(1, roster.summary().participant_count.?);

    // After a restart the store gives both events again.
    var restarted: RtcRoster = .init(gpa);
    defer restarted.deinit();
    try restarted.ingest(sticky("@a:x", "one", 0, 60_000), 40_000);
    try restarted.ingest(sticky("@b:x", "two", 0, 30_000), 40_000);
    try expectEqual(1, restarted.summary().participant_count.?);
    // Whoever left does not return with an older copy of the join.
    restarted.leave("@a:x", "one", 100_000);
    try restarted.ingest(sticky("@a:x", "one", 0, 60_000), 41_000);
    try expectEqual(0, restarted.summary().participant_count.?);
    try expect(!restarted.expire(100_000)); // Nobody who was shown went away.
}

const Server = struct {
    server: TestServer = undefined,
    seen: std.ArrayList([]u8) = .empty,
    replies: []const TestServer.Reply,

    fn unused(_: *TestServer, _: Text, _: Text, _: Text) TestServer.Reply {
        unreachable;
    }

    fn start(self: *Server) !void {
        try self.server.start(io, unused);
        self.server.userdata = self;
        self.server.request_handler = handle;
    }

    fn deinit(self: *Server) void {
        self.server.deinit();
        for (self.seen.items) |text| gpa.free(text);
        self.seen.deinit(gpa);
    }

    fn handle(server: *TestServer, request: TestServer.Request) TestServer.Reply {
        const self: *Server = @ptrCast(@alignCast(server.userdata.?));
        const index = self.seen.items.len;
        self.seen.append(gpa, std.fmt.allocPrint(gpa, "{s} {s} {s}", .{ request.method, request.target, request.body }) catch unreachable) catch unreachable;
        return if (index < self.replies.len) self.replies[index] else .{ .status = "500 Internal Server Error", .body = "{}" };
    }
};

test "rtc_membership: the requests are those of the server, and its answers are understood" {
    const no_encryption: TestServer.Reply = .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"\"}" };
    var server: Server = .{
        .replies = &.{
            .{ .status = "200 OK", .body = "{\"delay_id\":\"syd_1\"}" },
            no_encryption,
            .{ .status = "200 OK", .body = "{\"event_id\":\"$1\"}" },
            no_encryption, // The delayed event is gone.
            .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_UNKNOWN\",\"error\":\"\",\"org.matrix.msc4140.errcode\":\"M_MAX_DELAY_EXCEEDED\",\"org.matrix.msc4140.max_delay\":10000}" },
            .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_UNRECOGNIZED\",\"error\":\"\"}" },
            // The room turned encryption on, and the sync does not know yet.
            .{ .status = "200 OK", .body = "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}" },
        },
    };
    try server.start();
    defer server.deinit();
    var buffer: [64]u8 = undefined;
    var session = try matrix.auth.Session.init(gpa, .{ .base_url = try server.server.baseUrl(&buffer), .user_id = "@a:x", .device_id = "DEV", .access_token = "secret-token", .scheme_policy = .allow_loopback_http });
    defer session.deinit(gpa);
    var http: matrix.HttpClient = .init(gpa, io);
    defer http.deinit();
    const profile: RtcMembership.Profile = .{ .mode = .legacy_state, .delayed = .stable, .sticky = null, .room_id = "!r:x", .user_id = "@a:x", .device_id = "DEV", .slot_id = "m.call#ROOM", .member_id = "@a:x:DEV", .transport = .{ .service_url = "https://jwt.example.org" } };
    const Case = struct { Op, Answer };
    for ([_]Case{
        .{ .{ .schedule = .{ .delay_ms = 20_000 } }, .{ .scheduled = idOf("syd_1") } },
        .{ .{ .join = .{ .expires_ms = 1_000, .created_ts = null } }, .ok },
        .{ .{ .restart = idOf("syd_1") }, .gone },
        .{ .{ .schedule = .{ .delay_ms = 20_000 } }, .{ .too_long = 10_000 } },
        .{ .{ .schedule = .{ .delay_ms = 10_000 } }, .unsupported },
        .{ .{ .join = .{ .expires_ms = 1_000, .created_ts = null } }, .refused },
    }) |case| {
        const answer = try RtcMembership.perform(io, &http, gpa, &session, profile, case[0]);
        try expectEqual(std.meta.activeTag(case[1]), std.meta.activeTag(answer));
        switch (answer) {
            .scheduled => |id| try std.testing.expectEqualStrings("syd_1", id.text()),
            .too_long => |max| try expectEqual(10_000, max.?),
            else => {},
        }
    }
    // The last join was never sent.
    try expectEqual(server.replies.len, server.seen.items.len);
    try expect(std.mem.find(u8, server.seen.items[0], "/delayed_event/org.matrix.msc3401.call.member/") != null);
    try expect(std.mem.find(u8, server.seen.items[2], "PUT /_matrix/client/v3/rooms/") != null);
    try expect(std.mem.find(u8, server.seen.items[2], "\"foci_preferred\":[{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.example.org\"}]") != null);
    for (server.seen.items) |text| try expect(std.mem.find(u8, text, "secret-token") == null);
}

test "rtc_membership: a server with only the older form of delayed events still ends the membership" {
    const unknown: TestServer.Reply = .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_UNRECOGNIZED\",\"error\":\"\"}" };
    var server: Server = .{ .replies = &.{ unknown, .{ .status = "200 OK", .body = "{\"delay_id\":\"syd_1\"}" }, unknown, .{ .status = "200 OK", .body = "{}" } } };
    try server.start();
    defer server.deinit();
    var buffer: [64]u8 = undefined;
    var session = try matrix.auth.Session.init(gpa, .{ .base_url = try server.server.baseUrl(&buffer), .user_id = "@a:x", .device_id = "DEV", .access_token = "secret-token", .scheme_policy = .allow_loopback_http });
    defer session.deinit(gpa);
    var http: matrix.HttpClient = .init(gpa, io);
    defer http.deinit();
    const profile: RtcMembership.Profile = .{ .mode = .legacy_state, .delayed = .msc4140, .sticky = null, .room_id = "!r:x", .user_id = "@a:x", .device_id = "DEV", .slot_id = "m.call#ROOM", .member_id = "@a:x:DEV", .transport = .{ .service_url = "https://jwt.example.org" } };
    const scheduled = try RtcMembership.perform(io, &http, gpa, &session, profile, .{ .schedule = .{ .delay_ms = 20_000 } });
    try std.testing.expectEqualStrings("syd_1", scheduled.scheduled.text());
    try expectEqual(.ok, std.meta.activeTag(try RtcMembership.perform(io, &http, gpa, &session, profile, .{ .restart = scheduled.scheduled })));
    try expectEqual(4, server.seen.items.len);
    for ([_]Text{ "PUT /_matrix/client/unstable/org.matrix.msc4140/rooms/", "?org.matrix.msc4140.delay=20000", "/delayed_events/syd_1/restart", "{\"action\":\"restart\"}" }, server.seen.items) |part, text| try expect(std.mem.find(u8, text, part) != null);
}
