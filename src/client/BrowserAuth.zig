//! Sign-in that the user finishes in the browser: OAuth 2.0 with PKCE (Matrix v1.19), or the legacy
//! SSO of servers without it. The browser comes back to a listener on 127.0.0.1 (RFC 8252). All of it
//! runs off the UI thread, which only opens the address in the `Handoff`.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const session_mod = @import("../session.zig");
const auth = matrix.auth;
const oauth = matrix.oauth;
const net = std.Io.net;
const HttpClient = matrix.HttpClient;
const freeSecret = session_mod.freeSecret;
const scheme_policy = session_mod.scheme_policy;
const Allocator = std.mem.Allocator;
const Text = []const u8;

/// Long enough to create an account or to look for a second factor.
pub const default_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10 * 60), .clock = .awake } };

const client_uri = "https://github.com/akiidjk/zatrix";
const loopback = "http://127.0.0.1";
const callback_path = "/callback";
const unfinished = i18n.mark("The server did not finish the sign-in. Try again.");
const mismatched = i18n.mark("The answer from the browser did not belong to this sign-in. Try again.");

pub const Error = error{ Canceled, ConcurrencyUnavailable, OutOfMemory };

/// The address for the browser, from the job to the UI thread.
pub const Handoff = struct {
    /// Written once, before `ready`. It carries the state of the attempt, so it is wiped.
    url: []u8 = &.{},
    ready: std.atomic.Value(bool) = .init(false),

    fn publish(self: *Handoff, allocator: Allocator, url: Text) error{OutOfMemory}!void {
        self.url = try allocator.dupe(u8, url);
        self.ready.store(true, .release);
    }

    pub fn get(self: *const Handoff) ?Text {
        return if (self.ready.load(.acquire)) self.url else null;
    }

    /// Only once the job has ended.
    pub fn deinit(self: *Handoff, allocator: Allocator) void {
        freeSecret(allocator, self.url);
        self.* = .{};
    }
};

/// The ways to sign in to a server without OAuth 2.0, among them SSO.
pub const Offer = struct {
    server: []u8,
    flows: auth.LoginFlows,

    /// Takes over `flows`.
    pub fn init(allocator: Allocator, server: Text, flows: *auth.LoginFlowsOutcome) error{OutOfMemory}!Offer {
        const copy = try allocator.dupe(u8, server);
        defer flows.* = .{ .failed = .invalid_response };
        return .{ .server = copy, .flows = flows.flows };
    }

    pub fn deinit(self: *Offer, allocator: Allocator) void {
        allocator.free(self.server);
        self.flows.deinit(allocator);
        self.* = undefined;
    }

    pub fn providers(self: Offer) []const auth.IdentityProvider {
        return if (self.flows.ssoFlow()) |sso| sso.identity_providers else &.{};
    }
};

pub const Method = union(enum) {
    /// OAuth 2.0 if the server has it, and else what it offers.
    discover,
    /// Legacy SSO, with the ID of an identity provider or the choice of the server.
    sso: ?Text,
};

pub const Outcome = union(enum) {
    signed_in: struct { session: auth.Session, oauth: ?session_mod.OAuth = null },
    offer: Offer,
    failure: Text,
};

pub fn run(client: *HttpClient, io: std.Io, a: Allocator, server: Text, method: Method, handoff: *Handoff, timeout: std.Io.Timeout) Error!Outcome {
    switch (method) {
        .sso => |provider| return runSso(client, io, a, server, provider, handoff, timeout),
        .discover => {},
    }
    var found = try oauth.getAuthMetadata(client, a, server, .{ .scheme_policy = scheme_policy });
    defer found.deinit(a);
    if (found == .metadata) return runOAuth(client, io, a, server, found.metadata, handoff, timeout);

    var flows = try auth.getLoginFlows(client, a, server, .{ .scheme_policy = scheme_policy });
    defer flows.deinit(a);
    switch (flows) {
        .flows => |f| if (f.ssoFlow() == null) return .{ .failure = i18n.mark("This server has no sign-in in the browser. Use your password.") },
        .failed => |reason| return .{ .failure = flowsFailure(reason) },
    }
    return .{ .offer = try .init(a, server, &flows) };
}

pub fn flowsFailure(reason: auth.ErrorReason) Text {
    return switch (reason) {
        .invalid_base_url, .insecure_base_url => i18n.mark("Enter a valid HTTPS homeserver URL."),
        else => i18n.mark("Could not load sign-in methods."),
    };
}

fn runOAuth(client: *HttpClient, io: std.Io, a: Allocator, server: Text, metadata: oauth.AuthMetadata, handoff: *Handoff, timeout: std.Io.Timeout) Error!Outcome {
    const registration_endpoint = metadata.registration_endpoint orelse
        return .{ .failure = i18n.mark("This server does not let new apps sign in.") };
    var listener = Listener.open(io, callback_path) catch return .{ .failure = Listener.failure };
    defer listener.deinit(io, a);

    var registered = try register(client, a, registration_endpoint, false);
    defer registered.deinit(a);
    if (registered == .failed) return .{ .failure = i18n.mark("The server did not accept Zatrix as an app.") };
    const client_id = registered.registration.client_id;

    var pkce: oauth.Pkce = .generate(io);
    defer pkce.deinit();
    var state = nonce(io);
    defer std.crypto.secureZero(u8, &state);
    const device_id = newDeviceId(io);
    const scope = oauth.buildMatrixScope(a, &device_id) catch return error.OutOfMemory;
    defer a.free(scope);
    const redirect_uri = try listener.redirectUri(a);
    defer freeSecret(a, redirect_uri);
    {
        const url = oauth.buildAuthorizationUrl(a, metadata.authorization_endpoint, .{
            .client_id = client_id,
            .redirect_uri = redirect_uri,
            .scope = scope,
            .state = &state,
            .code_challenge = &pkce.challenge,
            .scheme_policy = scheme_policy,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failure = unfinished };
        defer freeSecret(a, url);
        try handoff.publish(a, url);
    }

    const answer = listener.wait(io, a, timeout) catch |err| return waitFailure(err);
    defer freeSecret(a, answer);
    var callback = oauth.parseAuthorizationCallback(a, answer, &state, metadata.issuer) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failure = mismatched };
    defer callback.deinit(a);
    if (callback == .oauth_error) return .{ .failure = if (std.mem.eql(u8, callback.oauth_error.err, "access_denied"))
        i18n.mark("The sign-in was declined in the browser.")
    else
        i18n.mark("The server refused the sign-in. Try again.") };

    var exchanged = try oauth.exchangeAuthorizationCode(client, a, metadata.token_endpoint, .{
        .client_id = client_id,
        .code = callback.authorized.code,
        .redirect_uri = redirect_uri,
        .code_verifier = &pkce.verifier,
    }, .{ .scheme_policy = scheme_policy });
    defer exchanged.deinit(a);
    if (exchanged == .failed) return .{ .failure = unfinished };
    const tokens = exchanged.tokens;

    const outcome = try identify(client, a, server, tokens, &device_id);
    if (outcome == .failure) {
        try revoke(client, a, metadata, client_id, tokens);
        return outcome;
    }
    var session = outcome.signed_in.session;
    errdefer session.deinit(a);
    return .{ .signed_in = .{ .session = session, .oauth = try (session_mod.OAuth{
        .client_id = client_id,
        .token_endpoint = metadata.token_endpoint,
        .revocation_endpoint = metadata.revocation_endpoint,
    }).clone(a) } };
}

/// Every sign-in is a client of its own, as nothing of the last one is kept.
pub fn register(client: *HttpClient, a: Allocator, endpoint: Text, device_authorization: bool) Error!oauth.RegistrationOutcome {
    return oauth.registerClient(client, a, endpoint, .{
        .client_uri = client_uri,
        .client_name = "Zatrix",
        .application_type = .native,
        // Without the port, which the server has to ignore for a loopback address.
        .redirect_uris = &.{loopback ++ callback_path},
        .device_authorization = device_authorization,
    }, .{ .scheme_policy = scheme_policy });
}

pub fn newDeviceId(io: std.Io) [10]u8 {
    var device_id: [10]u8 = undefined;
    io.random(&device_id);
    for (&device_id) |*byte| byte.* = 'A' + byte.* % 26;
    return device_id;
}

/// Best effort, so that no device stays behind that nobody uses.
pub fn revoke(client: *HttpClient, a: Allocator, metadata: oauth.AuthMetadata, client_id: Text, tokens: oauth.OAuthTokens) Error!void {
    var revoked = try oauth.revokeToken(client, a, metadata.revocation_endpoint orelse return, .{
        .token = tokens.refresh_token orelse tokens.access_token,
        .client_id = client_id,
    }, .{ .scheme_policy = scheme_policy });
    revoked.deinit(a);
}

/// The tokens say nothing about the user, so the homeserver has to.
pub fn identify(client: *HttpClient, a: Allocator, server: Text, tokens: oauth.OAuthTokens, device_id: Text) Error!Outcome {
    var who = try auth.whoami(client, a, server, tokens.access_token, .{ .scheme_policy = scheme_policy });
    defer who.deinit(a);
    if (who == .failed) return .{ .failure = unfinished };
    const info = who.authenticated;
    if (!std.mem.eql(u8, info.device_id orelse "", device_id)) return .{ .failure = i18n.mark("The server signed in another device than this one. Try again.") };
    return sessionOutcome(auth.Session.init(a, .{
        .base_url = server,
        .scheme_policy = scheme_policy,
        .user_id = info.user_id,
        .access_token = tokens.access_token,
        .device_id = info.device_id,
        .refresh_token = tokens.refresh_token,
        .expires_in_ms = tokens.expiresInMs(),
    }));
}

fn sessionOutcome(result: auth.SessionInitError!auth.Session) error{OutOfMemory}!Outcome {
    const session = result catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failure = unfinished };
    return .{ .signed_in = .{ .session = session } };
}

fn runSso(client: *HttpClient, io: std.Io, a: Allocator, server: Text, provider: ?Text, handoff: *Handoff, timeout: std.Io.Timeout) Error!Outcome {
    // This flow has no state parameter. Without a path that nobody can guess, any page could have the
    // browser sign in here to an account of its own.
    var secret = nonce(io);
    defer std.crypto.secureZero(u8, &secret);
    const path = try std.mem.concat(a, u8, &.{ callback_path, "/", &secret });
    defer freeSecret(a, path);
    var listener = Listener.open(io, path) catch return .{ .failure = Listener.failure };
    defer listener.deinit(io, a);
    {
        const redirect_uri = try listener.redirectUri(a);
        defer freeSecret(a, redirect_uri);
        const url = auth.ssoRedirectUrl(a, server, scheme_policy, redirect_uri, provider) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failure = unfinished };
        defer freeSecret(a, url);
        try handoff.publish(a, url);
    }

    const answer = listener.wait(io, a, timeout) catch |err| return waitFailure(err);
    defer freeSecret(a, answer);
    const token = auth.extractSsoLoginTokenAlloc(a, answer) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failure = unfinished };
    defer freeSecret(a, token);
    var result = try auth.login(client, a, server, .{
        .credentials = .{ .token = .{ .token = token } },
        .initial_device_display_name = "Zatrix",
        .refresh_token = true,
    }, .{ .scheme_policy = scheme_policy });
    defer result.deinit(a);
    return switch (result) {
        .authenticated => |login| sessionOutcome(auth.Session.fromLogin(a, server, scheme_policy, login)),
        .failed => .{ .failure = unfinished },
    };
}

fn nonce(io: std.Io) [32]u8 {
    var random: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &random);
    io.random(&random);
    return std.fmt.bytesToHex(random, .lower);
}

fn waitFailure(err: Listener.WaitError) Error!Outcome {
    return switch (err) {
        error.Timeout => .{ .failure = i18n.mark("The browser took too long. Try again.") },
        error.ListenerFailed => .{ .failure = Listener.failure },
        error.Canceled, error.ConcurrencyUnavailable, error.OutOfMemory => |e| e,
    };
}

/// Waits on a port of 127.0.0.1 for one request to `path`, and takes the rest for noise.
const Listener = struct {
    const failure = i18n.mark("Zatrix could not listen for the answer of the browser.");
    const WaitError = Error || error{ Timeout, ListenerFailed };
    /// Browsers open spare connections and keep them idle, so one must not hold up the next. They end
    /// with the wait, and have no timeout of their own.
    const max_connections = 32;
    const max_head = 16 * 1024;
    const page = "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>Zatrix</title><p>You can close this tab and return to Zatrix.</p></html>";

    server: net.Server,
    path: Text,
    connections: std.Io.Group = .init,
    active: std.atomic.Value(usize) = .init(0),
    is_answered: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    /// The request target, written before `done`. Null then means that the listener failed.
    target: ?[]u8 = null,

    /// `path` is borrowed.
    fn open(io: std.Io, path: Text) !Listener {
        const address: net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .server = try address.listen(io, .{}), .path = path };
    }

    fn deinit(self: *Listener, io: std.Io, a: Allocator) void {
        self.server.deinit(io);
        if (self.target) |target| freeSecret(a, target);
    }

    fn redirectUri(self: *const Listener, a: Allocator) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(a, loopback ++ ":{d}{s}", .{ self.server.socket.address.getPort(), self.path });
    }

    /// The address that the browser came back to. Release it with `freeSecret`. Leaves no task behind.
    fn wait(self: *Listener, io: std.Io, a: Allocator, timeout: std.Io.Timeout) WaitError![]u8 {
        var accepting = try io.concurrent(accept, .{ self, io, a });
        defer {
            accepting.cancel(io);
            self.connections.cancel(io);
        }
        const deadline = timeout.toDeadline(io);
        // Zig 0.17.0 returns `error.Timeout` on spurious futex wakeups, including the cancellation
        // signal on Linux; retry until either cancellation is observed or the deadline expires.
        while (true) {
            self.done.waitTimeout(io, deadline) catch |err| switch (err) {
                error.Timeout => {
                    try io.checkCancel();
                    if (deadline.toDurationFromNow(io)) |remaining| {
                        if (remaining.raw.nanoseconds <= 0) return error.Timeout;
                    }
                    continue;
                },
                error.Canceled => return error.Canceled,
            };
            break;
        }
        return std.mem.concat(a, u8, &.{ loopback, self.target orelse return error.ListenerFailed });
    }

    fn accept(self: *Listener, io: std.Io, a: Allocator) void {
        while (true) {
            const stream = self.server.accept(io) catch |err| {
                if (err == error.ConnectionAborted) continue;
                if (err != error.Canceled and !self.is_answered.swap(true, .acq_rel)) self.done.set(io);
                return;
            };
            if (self.active.fetchAdd(1, .monotonic) < max_connections) {
                if (self.connections.concurrent(io, serve, .{ self, io, a, stream })) |_| continue else |_| {}
            }
            _ = self.active.fetchSub(1, .monotonic);
            stream.close(io);
        }
    }

    fn serve(self: *Listener, io: std.Io, a: Allocator, stream: net.Stream) void {
        defer _ = self.active.fetchSub(1, .monotonic);
        defer stream.close(io);
        var head: [max_head]u8 = undefined;
        defer std.crypto.secureZero(u8, &head);
        var reader = stream.reader(io, &head);
        var buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        const out = &writer.interface;
        while (std.mem.find(u8, reader.interface.buffered(), "\r\n\r\n") == null) {
            if (reader.interface.bufferedLen() == head.len) return respond(out, "431 Request Header Fields Too Large", "");
            reader.interface.fillMore() catch return;
        }
        const target = parseTarget(reader.interface.buffered(), self.path) catch |err| return respond(out, switch (err) {
            error.BadRequest => "400 Bad Request",
            error.NotFound => "404 Not Found",
            error.MethodNotAllowed => "405 Method Not Allowed\r\nAllow: GET",
        }, "");
        const copy = a.dupe(u8, target) catch return respond(out, "503 Service Unavailable", "");
        const is_first = !self.is_answered.swap(true, .acq_rel);
        // Before `done`, which ends all connections.
        respond(out, "200 OK", page);
        if (!is_first) return freeSecret(a, copy);
        self.target = copy;
        self.done.set(io);
    }

    fn respond(out: *std.Io.Writer, status: Text, body: Text) void {
        out.print("HTTP/1.1 {s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-store\r\n" ++
            "Content-Security-Policy: default-src 'none'\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }) catch return;
        out.flush() catch {};
    }

    fn parseTarget(head: Text, path: Text) error{ BadRequest, NotFound, MethodNotAllowed }!Text {
        var parts = std.mem.splitScalar(u8, std.mem.sliceTo(head, '\r'), ' ');
        const method = parts.first();
        const target = parts.next() orelse return error.BadRequest;
        if (!std.mem.startsWith(u8, parts.next() orelse "", "HTTP/1.") or parts.next() != null) return error.BadRequest;
        for (target) |byte| if (!std.ascii.isPrint(byte)) return error.BadRequest;
        if (!std.mem.eql(u8, method, "GET")) return error.MethodNotAllowed;
        if (!std.mem.eql(u8, std.mem.sliceTo(target, '?'), path)) return error.NotFound;
        return target;
    }
};

test "only a plain GET of the expected path counts as the answer of the browser" {
    const parse = Listener.parseTarget;
    try std.testing.expectEqualStrings("/callback?code=c&state=s", try parse("GET /callback?code=c&state=s HTTP/1.1\r\nHost: x\r\n\r\n", "/callback"));
    for ([_]struct { Text, anyerror }{
        .{ "POST /callback?code=c HTTP/1.1\r\n\r\n", error.MethodNotAllowed },
        .{ "GET /favicon.ico HTTP/1.1\r\n\r\n", error.NotFound },
        .{ "GET /callback/more?code=c HTTP/1.1\r\n\r\n", error.NotFound },
        .{ "GET http://127.0.0.1/callback HTTP/1.1\r\n\r\n", error.NotFound },
        .{ "GET /callback\r\n\r\n", error.BadRequest },
        .{ "GET /callback?a b HTTP/1.1\r\n\r\n", error.BadRequest },
        .{ "GET /callback?a\x01 HTTP/1.1\r\n\r\n", error.BadRequest },
        .{ "GET /callback PRI/2.0\r\n\r\n", error.BadRequest },
        .{ "\r\n\r\n", error.BadRequest },
    }) |case| try std.testing.expectError(case[1], parse(case[0], "/callback"));
}

fn exchange(io: std.Io, address: *const net.IpAddress, request: Text, answer: []u8) !Text {
    var stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(request);
    var reader = stream.reader(io, &.{});
    return answer[0..try reader.interface.readSliceShort(answer)];
}

test "the listener ignores noise and idle connections, and its page repeats nothing of the request" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var listener = try Listener.open(io, "/callback");
    defer listener.deinit(io, a);
    const address = listener.server.socket.address;
    var waiting = try io.concurrent(Listener.wait, .{ &listener, io, a, default_timeout });
    defer if (waiting.cancel(io)) |answer| freeSecret(a, answer) else |_| {};

    // As browsers do, before the request that counts.
    var idle = try address.connect(io, .{ .mode = .stream });
    defer idle.close(io);
    var buffer: [2048]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, try exchange(io, &address, "GET /favicon.ico HTTP/1.1\r\n\r\n", &buffer), "HTTP/1.1 404 "));
    try std.testing.expect(std.mem.startsWith(u8, try exchange(io, &address, "POST /callback?code=evil HTTP/1.1\r\n\r\n", &buffer), "HTTP/1.1 405 "));
    const large = "GET /callback HTTP/1.1\r\nCookie: ";
    const oversized = try a.alloc(u8, Listener.max_head);
    defer a.free(oversized);
    @memset(oversized, 'x');
    @memcpy(oversized[0..large.len], large);
    try std.testing.expect(std.mem.startsWith(u8, try exchange(io, &address, oversized, &buffer), "HTTP/1.1 431 "));

    const response = try exchange(io, &address, "GET /callback?code=synthetic HTTP/1.1\r\n\r\n", &buffer);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.find(u8, response, "Cache-Control: no-store\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, Listener.page));
    try std.testing.expect(std.mem.find(u8, response, "synthetic") == null);
    const answer = try waiting.await(io);
    try std.testing.expectEqualStrings("http://127.0.0.1/callback?code=synthetic", answer);
}

test "the wait for the browser ends by itself, or when it is canceled, and closes the port" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const address = blk: {
        var listener = try Listener.open(io, "/callback");
        defer listener.deinit(io, a);
        const short: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } };
        try std.testing.expectError(error.Timeout, listener.wait(io, a, short));
        var waiting = try io.concurrent(Listener.wait, .{ &listener, io, a, default_timeout });
        // Let the task block inside `waitTimeout` so cancellation interrupts the live futex wait.
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
        try std.testing.expectError(error.Canceled, waiting.cancel(io));
        break :blk listener.server.socket.address;
    };
    try std.testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
}
