//! Headless worker tests for Simplified Sliding Sync (MSC4186): capability discovery,
//! progressive room window expansion, active room subscriptions, bounded `M_UNKNOWN_POS` recovery,
//! live-suffix notification filtering, transient probe retries, and automatic fallback to `/v3/sync`.
const std = @import("std");
const matrix = @import("matrix");
const Inbox = @import("Inbox.zig");
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const TestServer = session_mod.TestServer;
const ss = matrix.sliding_sync;
const gpa = std.testing.allocator;
const io = std.testing.io;
const Text = []const u8;

const RecordedHit = struct {
    has_pos: bool,
    has_pos_p1: bool,
    has_pos_p2: bool,
    has_window_29: bool,
    has_window_79: bool,
    has_sub: bool,
    has_td_since_1: bool,
};

const MockSlidingServer = struct {
    const Scenario = enum { recovery, always_unknown_pos, historical_expansion, transient_probe, fallback_suppresses_notices };

    scenario: Scenario = .recovery,
    advertise_sliding: std.atomic.Value(bool) = .init(true),
    versions_503: std.atomic.Value(bool) = .init(false),
    reject_sliding_404: bool = false,
    versions_hits: std.atomic.Value(usize) = .init(0),
    sliding_hits: std.atomic.Value(usize) = .init(0),
    v3_hits: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    hits: [16]RecordedHit = undefined,
    hits_len: usize = 0,

    fn record(self: *MockSlidingServer, target: Text, body: Text) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.hits_len >= self.hits.len) return;
        self.hits[self.hits_len] = .{
            .has_pos = std.mem.find(u8, target, "pos=") != null,
            .has_pos_p1 = std.mem.find(u8, target, "pos=p1") != null,
            .has_pos_p2 = std.mem.find(u8, target, "pos=p2") != null,
            .has_window_29 = std.mem.find(u8, body, "[[0,29]]") != null,
            .has_window_79 = std.mem.find(u8, body, "[[0,79]]") != null,
            .has_sub = std.mem.find(u8, body, "\"!sub:matrix.test\":{\"required_state\":[[\"*\",\"*\"]]") != null,
            .has_td_since_1 = std.mem.find(u8, body, "\"since\":\"td_1\"") != null,
        };
        self.hits_len += 1;
    }

    fn handle(srv: *TestServer, target: Text, _: Text, body: Text) TestServer.Reply {
        const self: *MockSlidingServer = @ptrCast(@alignCast(srv.userdata.?));
        if (std.mem.eql(u8, target, "/_matrix/client/versions")) {
            _ = self.versions_hits.fetchAdd(1, .acq_rel);
            if (self.versions_503.load(.acquire)) {
                return .{ .status = "503 Service Unavailable", .body = "{\"errcode\":\"M_UNKNOWN\",\"error\":\"temporarily unavailable\"}" };
            }
            return .{ .status = "200 OK", .body = if (self.advertise_sliding.load(.acquire))
                "{\"versions\":[\"v1.19\"],\"unstable_features\":{\"org.matrix.simplified_msc3575\":true}}"
            else
                "{\"versions\":[\"v1.19\"]}" };
        }
        if (std.mem.startsWith(u8, target, "/_matrix/client/v3/account/whoami")) {
            return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\"}" };
        }
        if (std.mem.startsWith(u8, target, ss.endpoint_path)) {
            const hit = self.sliding_hits.fetchAdd(1, .acq_rel);
            self.record(target, body);
            if (self.reject_sliding_404) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_UNRECOGNIZED\",\"error\":\"Unrecognized request\"}" };
            }
            switch (self.scenario) {
                .recovery => {
                    if (hit == 0) {
                        return .{
                            .status = "200 OK",
                            .body =
                            \\{"pos":"p1","lists":{"rooms":{"count":80},"spaces":{"count":0},"invites":{"count":0}},
                            \\"rooms":{"!r1:matrix.test":{"initial":true,"required_state":[
                            \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n1","origin_server_ts":1000,"content":{"name":"Sliding Room"}},
                            \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1000,"content":{"membership":"join"}}
                            \\],"timeline":[{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$msg1","origin_server_ts":2000,"content":{"msgtype":"m.text","body":"Hello via MSC4186"}}]}},
                            \\"extensions":{"to_device":{"next_batch":"td_1","events":[]}}}
                            ,
                        };
                    }
                    if (hit == 1) {
                        return .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_UNKNOWN_POS\",\"error\":\"Expired\"}" };
                    }
                    if (hit == 2) {
                        return .{
                            .status = "200 OK",
                            .body =
                            \\{"pos":"p2","lists":{"rooms":{"count":80},"spaces":{"count":0},"invites":{"count":0}},
                            \\"rooms":{"!r2:matrix.test":{"initial":true,"required_state":[
                            \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n2","origin_server_ts":1000,"content":{"name":"Recovered Room"}},
                            \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m2","origin_server_ts":1000,"content":{"membership":"join"}}
                            \\],"timeline":[]}}}
                            ,
                        };
                    }
                    return .{
                        .status = "200 OK",
                        .body = "{\"pos\":\"p3\",\"lists\":{\"rooms\":{\"count\":80},\"spaces\":{\"count\":0},\"invites\":{\"count\":0}}}",
                    };
                },
                .always_unknown_pos => {
                    if (hit == 0) {
                        return .{
                            .status = "200 OK",
                            .body =
                            \\{"pos":"p1","lists":{"rooms":{"count":10},"spaces":{"count":0},"invites":{"count":0}},
                            \\"rooms":{"!r1:matrix.test":{"initial":true,"required_state":[
                            \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n1","origin_server_ts":1000,"content":{"name":"Sliding Room"}},
                            \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1000,"content":{"membership":"join"}}
                            \\],"timeline":[]}}}
                            ,
                        };
                    }
                    return .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_UNKNOWN_POS\",\"error\":\"Always expired\"}" };
                },
                .historical_expansion => {
                    if (hit == 0) {
                        return .{
                            .status = "200 OK",
                            .body =
                            \\{"pos":"p1","lists":{"rooms":{"count":40},"spaces":{"count":0},"invites":{"count":0}},
                            \\"rooms":{"!r1:matrix.test":{"initial":true,"num_live":0,"required_state":[
                            \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n1","origin_server_ts":1000,"content":{"name":"Main Room"}},
                            \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1000,"content":{"membership":"join"}},
                            \\{"type":"m.room.member","state_key":"@bob:matrix.test","sender":"@bob:matrix.test","event_id":"$m1b","origin_server_ts":1000,"content":{"membership":"join"}}
                            \\],"timeline":[]}}}
                            ,
                        };
                    }
                    if (hit == 1) {
                        return .{
                            .status = "200 OK",
                            .body =
                            \\{"pos":"p2","lists":{"rooms":{"count":40},"spaces":{"count":0},"invites":{"count":0}},
                            \\"rooms":{
                            \\"!r2:matrix.test":{"initial":true,"num_live":0,"required_state":[
                            \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n2","origin_server_ts":1000,"content":{"name":"Expanded Room"}},
                            \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m2","origin_server_ts":1000,"content":{"membership":"join"}},
                            \\{"type":"m.room.member","state_key":"@bob:matrix.test","sender":"@bob:matrix.test","event_id":"$m2b","origin_server_ts":1000,"content":{"membership":"join"}}
                            \\],"timeline":[{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$old_r2","origin_server_ts":1500,"content":{"msgtype":"m.text","body":"Old historical message"}}]},
                            \\"!r1:matrix.test":{"initial":false,"num_live":1,"timeline":[
                            \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$old_r1","origin_server_ts":1600,"content":{"msgtype":"m.text","body":"Old in r1"}},
                            \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$live_r1","origin_server_ts":2500,"content":{"msgtype":"m.text","body":"Live ping"}}
                            \\]}
                            \\}}
                            ,
                        };
                    }
                    return .{ .status = "200 OK", .body = "{\"pos\":\"p3\",\"lists\":{\"rooms\":{\"count\":40}}}" };
                },
                .transient_probe => {
                    return .{
                        .status = "200 OK",
                        .body =
                        \\{"pos":"p1","lists":{"rooms":{"count":1},"spaces":{"count":0},"invites":{"count":0}},
                        \\"rooms":{"!r1:matrix.test":{"initial":true,"required_state":[
                        \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n1","origin_server_ts":1000,"content":{"name":"Upgraded Room"}},
                        \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1000,"content":{"membership":"join"}}
                        \\],"timeline":[]}}}
                        ,
                    };
                },
                .fallback_suppresses_notices => {
                    if (hit == 0) {
                        return .{
                            .status = "200 OK",
                            .body =
                            \\{"pos":"p1","lists":{"rooms":{"count":1},"spaces":{"count":0},"invites":{"count":0}},
                            \\"rooms":{"!r1:matrix.test":{"initial":true,"required_state":[
                            \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n1","origin_server_ts":1000,"content":{"name":"Sliding Room"}},
                            \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1000,"content":{"membership":"join"}}
                            \\],"timeline":[]}}}
                            ,
                        };
                    }
                    return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_UNRECOGNIZED\",\"error\":\"Disabled\"}" };
                },
            }
        }
        if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
            _ = self.v3_hits.fetchAdd(1, .acq_rel);
            if (self.scenario == .fallback_suppresses_notices) {
                return .{
                    .status = "200 OK",
                    .body =
                    \\{"next_batch":"v3_1","rooms":{"join":{"!r1:matrix.test":{"state_after":{"events":[
                    \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n1","origin_server_ts":1000,"content":{"name":"Fallback Room"}},
                    \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1000,"content":{"membership":"join"}},
                    \\{"type":"m.room.member","state_key":"@bob:matrix.test","sender":"@bob:matrix.test","event_id":"$m1b","origin_server_ts":1000,"content":{"membership":"join"}}
                    \\]},"timeline":{"events":[
                    \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$hist1","origin_server_ts":1500,"content":{"msgtype":"m.text","body":"Historical fallback message"}}
                    \\]}}}}}
                    ,
                };
            }
            return .{
                .status = "200 OK",
                .body = "{\"next_batch\":\"v3_1\",\"rooms\":{\"join\":{\"!r1:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$n1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Fallback Room\"}}]}}}}}",
            };
        }
        return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not found\"}" };
    }
};

fn testSession(base_url: Text) !matrix.auth.Session {
    return .init(gpa, .{
        .base_url = base_url,
        .scheme_policy = .allow_loopback_http,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok-alice",
    });
}

fn hasRoomNamed(rooms: []const Inbox.Room, expected: Text) bool {
    for (rooms) |room| if (std.mem.eql(u8, room.title, expected)) return true;
    return false;
}

test "Worker auto-detects MSC4186, expands room window, subscribes active room, and recovers from M_UNKNOWN_POS" {
    var mock: MockSlidingServer = .{ .scenario = .recovery };
    var server: TestServer = undefined;
    try server.start(io, MockSlidingServer.handle);
    server.userdata = &mock;
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var session = try testSession(try server.baseUrl(&url_buf));
    defer session.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: SecretStore.Fake = .{};
    defer keyring.deinit();

    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    worker.verified = false;
    worker.setSubscribedRoom("!sub:matrix.test");

    // Wait until all 4 sliding steps complete: initial -> expired expansion -> recovery -> re-expansion.
    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.ready and worker.syncs >= 3 and mock.sliding_hits.load(.acquire) >= 4 and worker.rooms.items.len == 2) {
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expectEqual(Inbox.SlidingSync.Mode.enabled, worker.sliding.mode);
    try std.testing.expectEqual(@as(usize, 0), mock.v3_hits.load(.acquire));
    try std.testing.expect(!worker.offline);
    try std.testing.expect(hasRoomNamed(worker.rooms.items, "Sliding Room"));
    try std.testing.expect(hasRoomNamed(worker.rooms.items, "Recovered Room"));

    mock.mutex.lockUncancelable(io);
    defer mock.mutex.unlock(io);
    try std.testing.expect(mock.hits_len >= 4);
    // Hit 0: initial fresh connection, [0,29], room subscription.
    try std.testing.expect(!mock.hits[0].has_pos);
    try std.testing.expect(mock.hits[0].has_window_29);
    try std.testing.expect(mock.hits[0].has_sub);
    // Hit 1: expanded window [0,79] with pos=p1 (server returns M_UNKNOWN_POS).
    try std.testing.expect(mock.hits[1].has_pos_p1);
    try std.testing.expect(mock.hits[1].has_window_79);
    // Hit 2: recovery with omitted pos, reset window [0,29], and preserved to-device cursor td_1.
    try std.testing.expect(!mock.hits[2].has_pos);
    try std.testing.expect(mock.hits[2].has_window_29);
    try std.testing.expect(mock.hits[2].has_td_since_1);
    // Hit 3: re-expansion [0,79] with recovered pos=p2.
    try std.testing.expect(mock.hits[3].has_pos_p2);
    try std.testing.expect(mock.hits[3].has_window_79);
}

test "Repeated M_UNKNOWN_POS enters offline backoff instead of looping indefinitely" {
    var mock: MockSlidingServer = .{ .scenario = .always_unknown_pos };
    var server: TestServer = undefined;
    try server.start(io, MockSlidingServer.handle);
    server.userdata = &mock;
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var session = try testSession(try server.baseUrl(&url_buf));
    defer session.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: SecretStore.Fake = .{};
    defer keyring.deinit();

    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    worker.verified = false;

    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.offline) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expect(worker.offline);
    // Initial sync (hit 0) + expired pos=p1 (hit 1) + single immediate recovery without pos (hit 2).
    try std.testing.expectEqual(@as(usize, 3), mock.sliding_hits.load(.acquire));
}

test "Historical events during progressive expansion are persisted without generating notifications" {
    var mock: MockSlidingServer = .{ .scenario = .historical_expansion };
    var server: TestServer = undefined;
    try server.start(io, MockSlidingServer.handle);
    server.userdata = &mock;
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var session = try testSession(try server.baseUrl(&url_buf));
    defer session.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: SecretStore.Fake = .{};
    defer keyring.deinit();

    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    worker.verified = false;

    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.ready and worker.syncs >= 2 and worker.rooms.items.len == 2) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expect(hasRoomNamed(worker.rooms.items, "Main Room"));
    try std.testing.expect(hasRoomNamed(worker.rooms.items, "Expanded Room"));
    // Only the trailing live event in !r1 should notify; historical events in !r2 (num_live=0)
    // and older expanded event in !r1 (before num_live=1 suffix) must be suppressed.
    try std.testing.expectEqual(@as(usize, 1), worker.notices.items.len);
    try std.testing.expectEqualStrings("!r1:matrix.test", worker.notices.items[0].room_id);
    try std.testing.expectEqual(@as(u32, 1), worker.notices.items[0].count);
    try std.testing.expectEqualStrings("Live ping", worker.notices.items[0].body);
}

test "Transient /versions failure falls back to /v3/sync temporarily and upgrades on retry" {
    var mock: MockSlidingServer = .{ .scenario = .transient_probe };
    mock.versions_503.store(true, .release);
    var server: TestServer = undefined;
    try server.start(io, MockSlidingServer.handle);
    server.userdata = &mock;
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var session = try testSession(try server.baseUrl(&url_buf));
    defer session.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: SecretStore.Fake = .{};
    defer keyring.deinit();

    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    worker.verified = false;

    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.ready and mock.v3_hits.load(.acquire) >= 1) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expectEqual(Inbox.SlidingSync.Mode.retry_probe, worker.sliding.mode);
    try std.testing.expectEqual(@as(usize, 0), mock.sliding_hits.load(.acquire));

    // Recover `/versions` and retry: worker must re-probe and upgrade to MSC4186.
    mock.versions_503.store(false, .release);
    worker.retry();
    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.sliding.mode == .enabled and mock.sliding_hits.load(.acquire) >= 1) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expectEqual(Inbox.SlidingSync.Mode.enabled, worker.sliding.mode);
    try std.testing.expect(mock.sliding_hits.load(.acquire) >= 1);
}

test "Worker stays on /v3/sync when homeserver does not advertise org.matrix.simplified_msc3575" {
    var mock: MockSlidingServer = .{ .scenario = .recovery };
    mock.advertise_sliding.store(false, .release);
    var server: TestServer = undefined;
    try server.start(io, MockSlidingServer.handle);
    server.userdata = &mock;
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var session = try testSession(try server.baseUrl(&url_buf));
    defer session.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: SecretStore.Fake = .{};
    defer keyring.deinit();

    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    worker.verified = false;

    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.ready and worker.rooms.items.len == 1) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expectEqual(Inbox.SlidingSync.Mode.unsupported, worker.sliding.mode);
    try std.testing.expectEqual(@as(usize, 0), mock.sliding_hits.load(.acquire));
    try std.testing.expect(mock.v3_hits.load(.acquire) >= 1);
    try std.testing.expectEqualStrings("Fallback Room", worker.rooms.items[0].title);
}

test "Worker automatically falls back to /v3/sync if sliding sync endpoint returns 404 M_UNRECOGNIZED" {
    var mock: MockSlidingServer = .{ .scenario = .recovery, .reject_sliding_404 = true };
    var server: TestServer = undefined;
    try server.start(io, MockSlidingServer.handle);
    server.userdata = &mock;
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var session = try testSession(try server.baseUrl(&url_buf));
    defer session.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: SecretStore.Fake = .{};
    defer keyring.deinit();

    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    worker.verified = false;

    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.ready and worker.rooms.items.len == 1) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expectEqual(Inbox.SlidingSync.Mode.unsupported, worker.sliding.mode);
    try std.testing.expectEqual(@as(usize, 1), mock.sliding_hits.load(.acquire));
    try std.testing.expect(mock.v3_hits.load(.acquire) >= 1);
    try std.testing.expectEqualStrings("Fallback Room", worker.rooms.items[0].title);
}

test "Fallback to initial /v3/sync after an armed MSC4186 session suppresses historical notifications" {
    var mock: MockSlidingServer = .{ .scenario = .fallback_suppresses_notices };
    var server: TestServer = undefined;
    try server.start(io, MockSlidingServer.handle);
    server.userdata = &mock;
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var session = try testSession(try server.baseUrl(&url_buf));
    defer session.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var keyring: SecretStore.Fake = .{};
    defer keyring.deinit();

    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    worker.verified = false;

    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.sliding.mode == .unsupported and worker.syncs >= 2 and mock.v3_hits.load(.acquire) >= 1) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expectEqual(Inbox.SlidingSync.Mode.unsupported, worker.sliding.mode);
    try std.testing.expectEqualStrings("Fallback Room", worker.rooms.items[0].title);
    try std.testing.expectEqual(@as(usize, 0), worker.notices.items.len);
}
