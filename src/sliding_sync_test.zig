//! Headless worker tests for Simplified Sliding Sync (MSC4186): capability discovery,
//! progressive room window expansion, active room subscriptions, `M_UNKNOWN_POS` recovery,
//! and automatic fallback to `/v3/sync`.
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

const MockSlidingServer = struct {
    advertise_sliding: bool = true,
    reject_sliding_404: bool = false,
    expire_pos_once: bool = false,
    versions_hits: std.atomic.Value(usize) = .init(0),
    sliding_hits: std.atomic.Value(usize) = .init(0),
    v3_hits: std.atomic.Value(usize) = .init(0),
    saw_initial_window: std.atomic.Value(bool) = .init(false),
    saw_expanded_window: std.atomic.Value(bool) = .init(false),
    saw_room_subscription: std.atomic.Value(bool) = .init(false),
    saw_to_device_since_after_reset: std.atomic.Value(bool) = .init(false),
    expired_once: std.atomic.Value(bool) = .init(false),

    fn handle(srv: *TestServer, target: Text, _: Text, body: Text) TestServer.Reply {
        const self: *MockSlidingServer = @ptrCast(@alignCast(srv.userdata.?));
        if (std.mem.eql(u8, target, "/_matrix/client/versions")) {
            _ = self.versions_hits.fetchAdd(1, .acq_rel);
            return .{ .status = "200 OK", .body = if (self.advertise_sliding)
                "{\"versions\":[\"v1.19\"],\"unstable_features\":{\"org.matrix.simplified_msc3575\":true}}"
            else
                "{\"versions\":[\"v1.19\"]}" };
        }
        if (std.mem.startsWith(u8, target, "/_matrix/client/v3/account/whoami")) {
            return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\"}" };
        }
        if (std.mem.startsWith(u8, target, ss.endpoint_path)) {
            const hit = self.sliding_hits.fetchAdd(1, .acq_rel);
            if (self.reject_sliding_404) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_UNRECOGNIZED\",\"error\":\"Unrecognized request\"}" };
            }
            if (std.mem.find(u8, body, "[[0,29]]") != null) self.saw_initial_window.store(true, .release);
            if (std.mem.find(u8, body, "[[0,79]]") != null) self.saw_expanded_window.store(true, .release);
            if (std.mem.find(u8, body, "\"!sub:matrix.test\":{\"required_state\":[[\"*\",\"*\"]]") != null) {
                self.saw_room_subscription.store(true, .release);
            }
            if (self.expired_once.load(.acquire) and std.mem.find(u8, body, "\"since\":\"td_1\"") != null) {
                self.saw_to_device_since_after_reset.store(true, .release);
            }
            if (self.expire_pos_once and hit == 1 and !self.expired_once.swap(true, .acq_rel)) {
                return .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_UNKNOWN_POS\",\"error\":\"Expired\"}" };
            }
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
            return .{
                .status = "200 OK",
                .body = "{\"pos\":\"p2\",\"lists\":{\"rooms\":{\"count\":80}}}",
            };
        }
        if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
            _ = self.v3_hits.fetchAdd(1, .acq_rel);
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

test "Worker auto-detects MSC4186, expands room window, subscribes active room, and recovers from M_UNKNOWN_POS" {
    var mock: MockSlidingServer = .{ .advertise_sliding = true, .expire_pos_once = true };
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

    // Drive worker until initial sliding sync, M_UNKNOWN_POS reset, recovery, and expanded window all complete.
    for (0..4000) |_| {
        _ = worker.poll(io, root, &session, keyring.store(), false);
        if (worker.ready and
            mock.saw_initial_window.load(.acquire) and
            mock.saw_to_device_since_after_reset.load(.acquire) and
            mock.saw_expanded_window.load(.acquire) and
            mock.saw_room_subscription.load(.acquire))
        {
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try std.testing.expectEqual(Inbox.SlidingSync.Mode.enabled, worker.sliding.mode);
    try std.testing.expectEqual(@as(usize, 0), mock.v3_hits.load(.acquire));
    try std.testing.expect(!worker.offline);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expectEqualStrings("Sliding Room", worker.rooms.items[0].title);
}

test "Worker stays on /v3/sync when homeserver does not advertise org.matrix.simplified_msc3575" {
    var mock: MockSlidingServer = .{ .advertise_sliding = false };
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
    var mock: MockSlidingServer = .{ .advertise_sliding = true, .reject_sliding_404 = true };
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
