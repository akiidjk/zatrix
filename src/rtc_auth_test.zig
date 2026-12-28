//! Which servers a call may use, and what they get to see.
const std = @import("std");
const matrix = @import("matrix");
const contracts = @import("calls/RtcContracts.zig");
const RtcAuth = @import("client/RtcAuth.zig");
const RtcDiscovery = @import("client/RtcDiscovery.zig");
const TestServer = @import("session.zig").TestServer;
const rtc = contracts.rtc;
const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Text = []const u8;

const Route = struct { path: Text, reply: TestServer.Reply };
const Seen = struct { path: []u8, auth: []u8, body: []u8 };

/// Answers by path, and keeps what it was sent.
const Server = struct {
    server: TestServer = undefined,
    routes: []const Route,
    seen: std.ArrayList(Seen) = .empty,
    base: [64]u8 = undefined,
    url: Text = "",

    fn unused(_: *TestServer, _: Text, _: Text, _: Text) TestServer.Reply {
        unreachable;
    }

    fn start(self: *Server) !void {
        try self.server.start(io, unused);
        self.server.userdata = self;
        self.server.request_handler = handle;
        self.url = try self.server.baseUrl(&self.base);
    }

    fn deinit(self: *Server) void {
        self.server.deinit();
        for (self.seen.items) |seen| inline for (.{ "path", "auth", "body" }) |name| gpa.free(@field(seen, name));
        self.seen.deinit(gpa);
    }

    fn handle(server: *TestServer, request: TestServer.Request) TestServer.Reply {
        const self: *Server = @ptrCast(@alignCast(server.userdata.?));
        self.seen.append(gpa, .{
            .path = gpa.dupe(u8, request.target) catch unreachable,
            .auth = gpa.dupe(u8, request.auth) catch unreachable,
            .body = gpa.dupe(u8, request.body) catch unreachable,
        }) catch unreachable;
        for (self.routes) |route| if (std.mem.endsWith(u8, request.target, route.path)) return route.reply;
        return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_UNRECOGNIZED\",\"error\":\"\"}" };
    }

    fn count(self: *const Server, path: Text) usize {
        var found: usize = 0;
        for (self.seen.items) |seen| found += @intFromBool(std.mem.endsWith(u8, seen.path, path));
        return found;
    }

    fn session(self: *const Server) !matrix.auth.Session {
        return .init(gpa, .{ .base_url = self.url, .user_id = "@a:x", .device_id = "DEV", .access_token = "matrix-secret", .scheme_policy = .allow_loopback_http });
    }
};

const openid_route: Route = .{ .path = "/openid/request_token", .reply = .{ .status = "200 OK", .body = "{\"access_token\":\"openid-secret\",\"token_type\":\"Bearer\",\"matrix_server_name\":\"x\",\"expires_in\":3600}" } };

fn requestOf(transport: rtc.LiveKit, trusted: []const rtc.Transport) RtcAuth.Request {
    return .{ .transport = transport, .trusted = trusted, .tokens = .stable, .room_id = "!r:x", .slot_id = "m.call#ROOM", .member_id = "m1", .device_id = "DEV", .policy = .allow_loopback };
}

test "rtc_auth: an untrusted focus receives nothing" {
    var home: Server = .{ .routes = &.{openid_route} };
    try home.start();
    defer home.deinit();
    var stranger: Server = .{ .routes = &.{.{ .path = "/sfu/get", .reply = .{ .status = "200 OK", .body = "{\"url\":\"wss://sfu.example.org\",\"jwt\":\"j\"}" } }} };
    try stranger.start();
    defer stranger.deinit();
    var session = try home.session();
    defer session.deinit(gpa);
    var http: matrix.HttpClient = .init(gpa, io);
    defer http.deinit();
    // Another participant named the server, and the homeserver has another one.
    var outcome = try RtcAuth.authorize(io, &http, gpa, &session, requestOf(.{ .service_url = stranger.url }, &.{.{ .livekit = .{ .service_url = "https://jwt.example.org" } }}));
    defer outcome.deinit(gpa);
    try expectEqual(RtcAuth.Failure.untrusted, outcome.failed);
    try expectEqual(0, stranger.seen.items.len);
    try expectEqual(0, home.seen.items.len); // There was not even a token to lose.
}

test "rtc_auth: the service gets the OpenID token and never the one of Matrix" {
    var home: Server = .{ .routes = &.{openid_route} };
    try home.start();
    defer home.deinit();
    var service: Server = .{ .routes = &.{.{ .path = "/sfu/get", .reply = .{ .status = "200 OK", .body = "{\"url\":\"ws://127.0.0.1:7880\",\"jwt\":\"the.jwt\"}" } }} };
    try service.start();
    defer service.deinit();
    var session = try home.session();
    defer session.deinit(gpa);
    var http: matrix.HttpClient = .init(gpa, io);
    defer http.deinit();
    const transport: rtc.LiveKit = .{ .service_url = service.url };
    var outcome = try RtcAuth.authorize(io, &http, gpa, &session, requestOf(transport, &.{.{ .livekit = transport }}));
    defer outcome.deinit(gpa);
    try std.testing.expectEqualStrings("the.jwt", outcome.credentials.jwt);
    const seen = service.seen.items[0];
    try std.testing.expectEqualStrings("/sfu/get", seen.path);
    try std.testing.expectEqualStrings("", seen.auth);
    try expect(std.mem.find(u8, seen.body, "openid-secret") != null);
    try expect(std.mem.find(u8, seen.body, "matrix-secret") == null);
    // Nor does a log.
    var buffer: [256]u8 = undefined;
    try expect(std.mem.find(u8, try std.fmt.bufPrint(&buffer, "{f}", .{outcome.credentials}), "the.jwt") == null);
}

test "rtc_auth: a refusal, a redirect or a bad answer ends it, without another try" {
    const Case = struct { TestServer.Reply, RtcAuth.Failure };
    for ([_]Case{
        .{ .{ .status = "401 Unauthorized", .body = "{}" }, .refused },
        .{ .{ .status = "403 Forbidden", .body = "{}" }, .refused },
        .{ .{ .status = "302 Found", .body = "" }, .redirected },
        .{ .{ .status = "307 Temporary Redirect", .body = "" }, .redirected },
        .{ .{ .status = "429 Too Many Requests", .body = "{}" }, .rate_limited },
        .{ .{ .status = "200 OK", .body = "not json" }, .invalid },
        .{ .{ .status = "200 OK", .body = "{\"url\":\"wss://sfu.example.org\",\"jwt\":\"\"}" }, .invalid },
        .{ .{ .status = "200 OK", .body = "{\"url\":\"ws://sfu.example.org\",\"jwt\":\"j\"}" }, .unsafe_address },
        .{ .{ .status = "200 OK", .body = "{\"url\":\"wss://u:p@sfu.example.org\",\"jwt\":\"j\"}" }, .unsafe_address },
        .{ .{ .status = "200 OK", .body = "{\"url\":\"wss://10.0.0.1\",\"jwt\":\"j\"}" }, .unsafe_address },
    }) |case| {
        var home: Server = .{ .routes = &.{openid_route} };
        try home.start();
        defer home.deinit();
        var service: Server = .{ .routes = &.{.{ .path = "/sfu/get", .reply = case[0] }} };
        try service.start();
        defer service.deinit();
        var session = try home.session();
        defer session.deinit(gpa);
        var http: matrix.HttpClient = .init(gpa, io);
        defer http.deinit();
        const transport: rtc.LiveKit = .{ .service_url = service.url };
        var outcome = try RtcAuth.authorize(io, &http, gpa, &session, requestOf(transport, &.{.{ .livekit = transport }}));
        defer outcome.deinit(gpa);
        try expectEqual(case[1], outcome.failed);
        try expectEqual(1, service.seen.items.len);
        try expectEqual(1, home.seen.items.len);
    }
}

test "rtc_auth: a homeserver that refuses a token is not bypassed through the older service" {
    var home: Server = .{ .routes = &.{ openid_route, .{ .path = "/rtc/livekit/get_token", .reply = .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"\"}" } } } };
    try home.start();
    defer home.deinit();
    var session = try home.session();
    defer session.deinit(gpa);
    var http: matrix.HttpClient = .init(gpa, io);
    defer http.deinit();
    // The transport offers both ways.
    const transport: rtc.LiveKit = .{ .url = "wss://sfu.example.org", .service_url = "https://jwt.example.org" };
    var outcome = try RtcAuth.authorize(io, &http, gpa, &session, requestOf(transport, &.{.{ .livekit = transport }}));
    defer outcome.deinit(gpa);
    try expectEqual(RtcAuth.Failure.refused, outcome.failed);
    try expectEqual(1, home.count("/get_token"));
    try expectEqual(0, home.count("/openid/request_token"));
}

test "rtc_auth: only addresses of public servers with TLS are taken" {
    const service = RtcDiscovery.Kind.service;
    for ([_]Text{
        "http://jwt.example.org",       "https://u:p@jwt.example.org", "https://jwt.example.org/#x", "https://jwt.example.org/?a=b",
        "https://localhost",            "https://127.0.0.1",           "https://10.1.2.3",           "https://192.168.0.1",
        "https://172.16.0.1",           "https://169.254.169.254",     "https://100.64.0.1",         "https://[::1]",
        "https://[::ffff:127.0.0.1]",   "https://[fd00::1]",           "https://[fe80::1]",          "https://router.local",
        "https://jwt",                  "https://0x7f.1",              "https://2130706433",         "wss://jwt.example.org",
        "https://jwt.example.org\r\nx", "ftp://jwt.example.org",       "",                           "https://",
        "https://jwt.localhost.",       "http://127.0.0.1",
    }) |url| expect(!RtcDiscovery.isSafe(url, service, .public)) catch |err| {
        std.debug.print("taken: {s}\n", .{url});
        return err;
    };
    for ([_]Text{ "https://jwt.example.org", "https://jwt.example.org:8443/lk", "https://8.8.8.8" }) |url| try expect(RtcDiscovery.isSafe(url, service, .public));
    try expect(RtcDiscovery.isSafe("wss://sfu.example.org", .sfu, .public));
    try expect(!RtcDiscovery.isSafe("ws://sfu.example.org", .sfu, .public));
    // The policy of the tests opens this computer, and no more.
    try expect(RtcDiscovery.isSafe("http://127.0.0.1:1", service, .allow_loopback));
    try expect(!RtcDiscovery.isSafe("https://10.0.0.1", service, .allow_loopback));
    try expect(!RtcDiscovery.isSafe("http://jwt.example.org", service, .allow_loopback));
    try expect(RtcDiscovery.isSame("https://JWT.example.org/", "https://jwt.example.org", service));
    try expect(!RtcDiscovery.isSame("https://jwt.example.org/a", "https://jwt.example.org/b", service));
}

test "rtc_auth: discovery goes from the new endpoint to the oldest, but not past a refusal" {
    const versions: Route = .{ .path = "/versions", .reply = .{ .status = "200 OK", .body = "{\"versions\":[\"v1.11\"],\"unstable_features\":{\"org.matrix.msc4140\":true}}" } };
    const focus = "{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.example.org\"}";
    const well_known: Route = .{ .path = "/.well-known/matrix/client", .reply = .{ .status = "200 OK", .body = "{\"org.matrix.msc4143.rtc_foci\":[" ++ focus ++ ",{\"type\":\"livekit\",\"livekit_service_url\":\"https://10.0.0.1\"}]}" } };
    const Case = struct { routes: []const Route, source: ?RtcDiscovery.Source, failure: ?RtcDiscovery.Failure = null };
    for ([_]Case{
        .{ .source = .stable, .routes = &.{ versions, .{ .path = "/v1/rtc/transports", .reply = .{ .status = "200 OK", .body = "{\"transports\":[" ++ focus ++ "]}" } } } },
        .{ .source = .msc4143, .routes = &.{ versions, .{ .path = "/org.matrix.msc4143/rtc/transports", .reply = .{ .status = "200 OK", .body = "{\"rtc_transports\":[" ++ focus ++ "]}" } }, well_known } },
        .{ .source = .well_known, .routes = &.{ versions, well_known } },
        .{ .source = null, .failure = .unavailable, .routes = &.{versions} },
        .{ .source = null, .failure = .refused, .routes = &.{ versions, well_known, .{ .path = "/v1/rtc/transports", .reply = .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"\"}" } } } },
        .{ .source = null, .failure = .invalid, .routes = &.{ versions, well_known, .{ .path = "/v1/rtc/transports", .reply = .{ .status = "200 OK", .body = "[" } } } },
    }) |case| {
        var home: Server = .{ .routes = case.routes };
        try home.start();
        defer home.deinit();
        var session = try home.session();
        defer session.deinit(gpa);
        var http: matrix.HttpClient = .init(gpa, io);
        defer http.deinit();
        var outcome = try RtcDiscovery.discover(&http, gpa, &session, .allow_loopback);
        defer outcome.deinit();
        if (case.failure) |failure| {
            try expectEqual(failure, outcome.failed);
            continue;
        }
        try expectEqual(case.source.?, outcome.found.source);
        // The one in the local network is left out.
        try expectEqual(1, outcome.found.transports.items.len);
        try expectEqual(null, outcome.found.features.sticky);
        try expectEqual(contracts.delayed_events.Mode.msc4140, outcome.found.features.delayed.?);
        for (home.seen.items) |seen| if (!std.mem.endsWith(u8, seen.path, "/transports")) try std.testing.expectEqualStrings("", seen.auth);
    }
}

test "rtc_auth: the membership does not depend on where the tokens come from" {
    const features: RtcDiscovery.Features = .{ .sticky = .stable, .delayed = .stable, .tokens = .msc4143 };
    try expectEqual(rtc.MembershipMode.sticky, features.membership(true, false));
    try expectEqual(rtc.MembershipMode.legacy_state, features.membership(false, false));
    // Older clients in the call would not see a sticky member.
    try expectEqual(rtc.MembershipMode.legacy_state, features.membership(true, true));
    try expectEqual(RtcAuth.Mode.homeserver, RtcAuth.modeOf(.{ .url = "wss://sfu.example.org" }));
    try expectEqual(RtcAuth.Mode.openid, RtcAuth.modeOf(.{ .service_url = "https://jwt.example.org" }));
}

test "rtc_auth: what held a token is zeroed before it is freed" {
    var memory: [256]u8 = @splat(0xaa);
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    var wiping: contracts.Wiping = .{ .child = fixed.allocator() };
    const token = try wiping.allocator().dupe(u8, "openid-secret");
    wiping.allocator().free(token);
    try expect(std.mem.find(u8, &memory, "openid") == null);
    var credentials: RtcAuth.Credentials = .{ .url = try fixed.allocator().dupe(u8, "wss://x"), .jwt = try fixed.allocator().dupe(u8, "the.jwt") };
    credentials.deinit(fixed.allocator());
    try expect(std.mem.find(u8, &memory, "the.jwt") == null);
}
