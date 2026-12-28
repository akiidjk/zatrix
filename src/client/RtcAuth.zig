//! Gets the token for the SFU: from the homeserver (MSC4195), or from the older service, which wants an OpenID
//! token of the user. The Matrix access token goes to the homeserver and nowhere else.
const std = @import("std");
const matrix = @import("matrix");
const contracts = @import("../calls/RtcContracts.zig");
const RtcDiscovery = @import("RtcDiscovery.zig");
const rtc = contracts.rtc;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Mode = enum { homeserver, openid };

/// The transport decides. A failure of the one is no reason to try the other.
pub fn modeOf(transport: rtc.LiveKit) Mode {
    return if (transport.url != null) .homeserver else .openid;
}

pub const Request = struct {
    transport: rtc.LiveKit,
    /// What `RtcDiscovery` found.
    trusted: []const rtc.Transport,
    tokens: rtc.TransportMode,
    room_id: Text,
    slot_id: Text,
    member_id: Text,
    device_id: Text,
    policy: RtcDiscovery.Policy,
};

/// Lets this device into the room on the SFU. `deinit` zeroes it.
pub const Credentials = struct {
    url: []u8,
    jwt: []u8,

    pub fn deinit(self: *Credentials, allocator: Allocator) void {
        contracts.freeSecret(allocator, self.jwt);
        allocator.free(self.url);
        self.* = undefined;
    }

    pub fn format(_: Credentials, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("Credentials{ [REDACTED] }");
    }
};

pub const Failure = enum {
    /// Nobody the user trusts named this server. It got nothing.
    untrusted,
    unsafe_address,
    refused,
    redirected,
    rate_limited,
    invalid,
    network,
};

pub const Outcome = union(enum) {
    credentials: Credentials,
    failed: Failure,

    pub fn deinit(self: *Outcome, allocator: Allocator) void {
        if (self.* == .credentials) self.credentials.deinit(allocator);
        self.* = undefined;
    }
};

const max_jwt = 16 * 1024;

pub fn authorize(io: std.Io, http: *matrix.HttpClient, allocator: Allocator, session: *const matrix.auth.Session, request: Request) contracts.Error!Outcome {
    const transport = request.transport;
    if (!RtcDiscovery.isTrusted(transport, request.trusted)) return .{ .failed = .untrusted };
    if (!RtcDiscovery.isAcceptable(transport, request.policy)) return .{ .failed = .unsafe_address };
    switch (modeOf(transport)) {
        .homeserver => {
            const url = transport.url.?;
            if (try unsafeToReach(io, url, .sfu, request.policy)) |failure| return .{ .failed = failure };
            var outcome = try rtc.requestLiveKitToken(http, allocator, session, .{
                .mode = request.tokens,
                .url = url,
                .room_id = request.room_id,
                .slot_id = request.slot_id,
                .member_id = request.member_id,
                .server_name = transport.server_name,
            }, .{});
            switch (outcome) {
                .failed => |*failure| {
                    defer failure.deinit();
                    return .{ .failed = failureOf(failure.*) };
                },
                .token => |*token| {
                    errdefer token.deinit(allocator);
                    if (!isToken(token.jwt)) {
                        token.deinit(allocator);
                        return .{ .failed = .invalid };
                    }
                    return .{ .credentials = .{ .url = try allocator.dupe(u8, url), .jwt = token.jwt } };
                },
            }
        },
        .openid => {
            const service = transport.service_url.?;
            // Before there is a token that could get lost.
            if (try unsafeToReach(io, service, .service, request.policy)) |failure| return .{ .failed = failure };
            var outcome = try contracts.openid.requestToken(http, allocator, session, .{});
            defer outcome.deinit(allocator);
            return switch (outcome) {
                .failed => |failure| .{ .failed = failureOf(failure) },
                .token => |token| exchange(io, http, allocator, token, service, request),
            };
        },
    }
}

fn unsafeToReach(io: std.Io, url: Text, kind: RtcDiscovery.Kind, policy: RtcDiscovery.Policy) error{Canceled}!?Failure {
    return switch (try RtcDiscovery.resolvesSafely(io, url, kind, policy)) {
        .safe => null,
        .unsafe => .unsafe_address,
        .unknown => .network,
    };
}

/// `POST {service}/sfu/get`, which never sees the Matrix access token. `HttpClient.post` follows no redirect.
fn exchange(io: std.Io, http: *matrix.HttpClient, allocator: Allocator, token: contracts.openid.Token, service: Text, request: Request) contracts.Error!Outcome {
    var wiping: contracts.Wiping = .{ .child = allocator };
    const temporary = wiping.allocator();
    const url = try std.mem.concat(allocator, u8, &.{ std.mem.trimEnd(u8, service, "/"), "/sfu/get" });
    defer allocator.free(url);
    const body = try std.json.Stringify.valueAlloc(temporary, .{
        .room = request.transport.alias orelse request.room_id,
        .openid_token = .{ .access_token = token.access_token, .token_type = token.token_type, .matrix_server_name = token.matrix_server_name, .expires_in = token.expires_in },
        .device_id = request.device_id,
    }, .{});
    defer temporary.free(body);
    var response = http.post(temporary, url, body, .{ .content_type = matrix.HttpClient.json_content_type, .max_body_bytes = 2 * max_jwt }) catch |err| return switch (err) {
        error.OutOfMemory, error.Canceled, error.ConcurrencyUnavailable => |e| e,
        error.ResponseTooLarge => .{ .failed = .invalid },
        else => .{ .failed = .network },
    };
    defer response.deinit(temporary);
    if (response.status != 200) return .{ .failed = failureOfStatus(response.status) };
    const doc = std.json.parseFromSlice(struct { url: Text, jwt: Text }, temporary, response.body, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid };
    defer doc.deinit();
    if (!isToken(doc.value.jwt)) return .{ .failed = .invalid };
    if (!RtcDiscovery.isSafe(doc.value.url, .sfu, request.policy)) return .{ .failed = .unsafe_address };
    if (try unsafeToReach(io, doc.value.url, .sfu, request.policy)) |failure| return .{ .failed = failure };
    const jwt = try allocator.dupe(u8, doc.value.jwt);
    errdefer contracts.freeSecret(allocator, jwt);
    return .{ .credentials = .{ .url = try allocator.dupe(u8, doc.value.url), .jwt = jwt } };
}

fn isToken(jwt: Text) bool {
    if (jwt.len == 0 or jwt.len > max_jwt) return false;
    for (jwt) |byte| if (byte <= ' ' or byte >= 0x7f) return false;
    return true;
}

fn failureOf(failure: matrix.rooms.Failure) Failure {
    return switch (failure) {
        .matrix_error => |err| failureOfStatus(err.value.status),
        .http_status => |status| failureOfStatus(status.status),
        .transport => .network,
        else => .invalid,
    };
}

fn failureOfStatus(status: u16) Failure {
    return switch (status) {
        300...399 => .redirected,
        429 => .rate_limited,
        400...428, 430...499 => .refused,
        else => .network,
    };
}
