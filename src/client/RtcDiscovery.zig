//! Which servers for calls the homeserver of the account offers, and which protocol it speaks with them.
//! Only what comes from here is trusted. What another participant names is not.
const std = @import("std");
const matrix = @import("matrix");
const contracts = @import("../calls/RtcContracts.zig");
const rtc = contracts.rtc;
const delayed_events = contracts.delayed_events;
const Allocator = std.mem.Allocator;
const Session = matrix.auth.Session;
const Text = []const u8;
const net = std.Io.net;

/// Tests run their servers on this computer. Nothing else may reach into the local network.
pub const Policy = enum { public, allow_loopback };

/// What the server can do, each on its own: a server can give out tokens the new way while its rooms still
/// have the old memberships.
pub const Features = struct {
    /// Null without sticky events.
    sticky: ?delayed_events.Mode = null,
    /// Null without delayed events.
    delayed: ?delayed_events.Mode = null,
    tokens: rtc.TransportMode = .msc4143,

    pub fn of(versions: matrix.discovery.Versions) Features {
        const stable = versions.supportsVersion("v1.20");
        return .{
            .sticky = if (stable) .stable else if (versions.supportsUnstableFeature("org.matrix.msc4354")) .msc4140 else null,
            .delayed = if (stable) .stable else if (versions.supportsUnstableFeature("org.matrix.msc4140")) .msc4140 else null,
            .tokens = if (versions.supportsUnstableFeature("org.matrix.msc4195.stable")) .stable else .msc4143,
        };
    }

    /// The new membership needs an open slot. Those who only know the older one would not see it.
    pub fn membership(self: Features, has_open_slot: bool, has_legacy_members: bool) rtc.MembershipMode {
        return if (self.sticky != null and has_open_slot and !has_legacy_members) .sticky else .legacy_state;
    }
};

pub const Source = enum { stable, msc4143, well_known };

pub const Found = struct {
    transports: rtc.TransportList,
    source: Source,
    features: Features,

    pub fn deinit(self: *Found) void {
        self.transports.deinit();
        self.* = undefined;
    }
};

pub const Failure = enum {
    /// The server has nothing to offer.
    unavailable,
    /// It said no. An older protocol is no way around that.
    refused,
    network,
    invalid,
};

pub const Outcome = union(enum) {
    found: Found,
    failed: Failure,

    pub fn deinit(self: *Outcome) void {
        if (self.* == .found) self.found.deinit();
        self.* = undefined;
    }
};

const max_body = 64 * 1024;

pub fn discover(http: *matrix.HttpClient, allocator: Allocator, session: *const Session, policy: Policy) contracts.Error!Outcome {
    const features = switch (try fetch(http, allocator, session, "/_matrix/client/versions")) {
        .body => |body| features: {
            defer allocator.free(body);
            var versions = matrix.discovery.parseVersions(allocator, body, max_body) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid };
            defer versions.deinit(allocator);
            break :features Features.of(versions);
        },
        .missing => Features{},
        .failed => |failure| return .{ .failed = failure },
    };
    for ([_]rtc.TransportMode{ .stable, .msc4143 }) |mode| {
        var outcome = try rtc.getTransports(http, allocator, session, mode, .{});
        switch (outcome) {
            .transports => |*list| {
                if (keepValid(list, policy)) return .{ .found = .{ .transports = list.*, .source = if (mode == .stable) .stable else .msc4143, .features = features } };
                list.deinit();
            },
            .failed => |*failure| {
                defer failure.deinit();
                if (failureOf(failure.*)) |reason| return .{ .failed = reason };
            },
        }
    }
    // The server name of the user is as trusted as the homeserver.
    const body = switch (policy) {
        .allow_loopback => try fetch(http, allocator, session, "/.well-known/matrix/client"),
        .public => body: {
            const name = session.user_id[(std.mem.findScalar(u8, session.user_id, ':') orelse return .{ .failed = .invalid }) + 1 ..];
            const url = matrix.discovery.wellKnownUrl(allocator, matrix.ServerName.parse(name) catch return .{ .failed = .invalid }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid };
            defer allocator.free(url);
            break :body try fetchUrl(http, allocator, url);
        },
    };
    switch (body) {
        .body => |bytes| {
            defer allocator.free(bytes);
            var list = rtc.parseWellKnownFoci(allocator, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid };
            if (keepValid(&list, policy)) return .{ .found = .{ .transports = list, .source = .well_known, .features = features } };
            list.deinit();
            return .{ .failed = .unavailable };
        },
        .missing => return .{ .failed = .unavailable },
        .failed => |failure| return .{ .failed = failure },
    }
}

/// Null if the server only does not know the endpoint, so that an older one can be asked.
fn failureOf(failure: matrix.rooms.Failure) ?Failure {
    const status = switch (failure) {
        .matrix_error => |err| err.value.status,
        .http_status => |status| status.status,
        .transport => return .network,
        else => return .invalid,
    };
    return switch (status) {
        404, 405 => null,
        401, 403 => .refused,
        else => .network,
    };
}

const Fetched = union(enum) { body: []u8, missing, failed: Failure };

fn fetch(http: *matrix.HttpClient, allocator: Allocator, session: *const Session, path: Text) contracts.Error!Fetched {
    const url = try std.mem.concat(allocator, u8, &.{ session.base_url, path });
    defer allocator.free(url);
    return fetchUrl(http, allocator, url);
}

/// Without credentials, as both documents are public.
fn fetchUrl(http: *matrix.HttpClient, allocator: Allocator, url: Text) contracts.Error!Fetched {
    var response = http.get(allocator, url, .{ .max_body_bytes = max_body, .redirects = .{ .follow = 3 } }) catch |err| return switch (err) {
        error.OutOfMemory, error.Canceled, error.ConcurrencyUnavailable => |e| e,
        else => .{ .failed = .network },
    };
    defer response.deinit(allocator);
    switch (response.status) {
        200 => {
            const body = response.body;
            response.body = &.{};
            return .{ .body = body };
        },
        404 => return .missing,
        else => return .{ .failed = .network },
    }
}

/// Leaves only the transports that can be used. False without any.
fn keepValid(list: *rtc.TransportList, policy: Policy) bool {
    const items = @constCast(list.items);
    var kept: usize = 0;
    for (items) |transport| {
        if (transport != .livekit or !isAcceptable(transport.livekit, policy)) continue;
        items[kept] = transport;
        kept += 1;
    }
    list.items = items[0..kept];
    return kept > 0;
}

pub fn isAcceptable(transport: rtc.LiveKit, policy: Policy) bool {
    if (transport.url) |url| if (!isSafe(url, .sfu, policy)) return false;
    if (transport.service_url) |url| if (!isSafe(url, .service, policy)) return false;
    return transport.url != null or transport.service_url != null;
}

pub const Kind = enum {
    /// `https://`, which gets an OpenID token.
    service,
    /// `wss://`, which gets a JWT.
    sfu,
};

const Address = struct { is_secure: bool, host: Text, port: u16 };

/// The scheme apart, both are the same kind of address, so the rules of the SDK for base URLs fit: no
/// credentials, query, fragment, dot segments or control bytes. `buffer` holds the result.
fn normalize(url: Text, kind: Kind, buffer: []u8) ?Text {
    const secure: Text, const plain: Text = switch (kind) {
        .service => .{ "https://", "http://" },
        .sfu => .{ "wss://", "ws://" },
    };
    const is_secure = std.ascii.startsWithIgnoreCase(url, secure);
    if (!is_secure and !std.ascii.startsWithIgnoreCase(url, plain)) return null;
    var scratch: [2 * matrix.discovery.max_base_url_bytes]u8 = undefined;
    const as_http = std.fmt.bufPrint(&scratch, "{s}{s}", .{ if (is_secure) "https://" else "http://", url[(if (is_secure) secure else plain).len..] }) catch return null;
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    return matrix.discovery.validateBaseUrl(fixed.allocator(), as_http, .allow_loopback_http) catch null;
}

fn addressOf(normalized: Text) ?Address {
    const uri = std.Uri.parse(normalized) catch return null;
    const is_secure = std.mem.eql(u8, uri.scheme, "https");
    return .{ .is_secure = is_secure, .host = switch (uri.host orelse return null) {
        inline .raw, .percent_encoded => |host| host,
    }, .port = uri.port orelse if (is_secure) 443 else 80 };
}

/// Whether a token may be sent there, as far as the address itself tells. See `resolvesSafely`.
pub fn isSafe(url: Text, kind: Kind, policy: Policy) bool {
    var buffer: [2 * matrix.discovery.max_base_url_bytes]u8 = undefined;
    const address = addressOf(normalize(url, kind, &buffer) orelse return false) orelse return false;
    if (policy == .allow_loopback and isLoopback(address.host)) return true;
    return address.is_secure and isPublicHost(address.host);
}

/// The same place, however it is written.
pub fn isSame(a: Text, b: Text, kind: Kind) bool {
    var buffers: [2][2 * matrix.discovery.max_base_url_bytes]u8 = undefined;
    const first = normalize(a, kind, &buffers[0]) orelse return false;
    const second = normalize(b, kind, &buffers[1]) orelse return false;
    return std.mem.eql(u8, first, second);
}

/// Whether the homeserver itself named this transport.
pub fn isTrusted(transport: rtc.LiveKit, trusted: []const rtc.Transport) bool {
    for (trusted) |other| {
        if (other != .livekit) continue;
        if (sameField(transport.url, other.livekit.url, .sfu) and sameField(transport.service_url, other.livekit.service_url, .service)) return true;
    }
    return false;
}

fn sameField(a: ?Text, b: ?Text, kind: Kind) bool {
    return if (a) |x| (if (b) |y| isSame(x, y, kind) else false) else b == null;
}

fn isLoopback(host: Text) bool {
    if (std.mem.eql(u8, host, "localhost")) return true;
    const ip = parseIp(host) orelse return false;
    return switch (ip) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &net.Ip6Address.loopback(0).bytes),
    };
}

fn parseIp(host: Text) ?net.IpAddress {
    return net.IpAddress.parse(std.mem.trim(u8, host, "[]"), 0) catch null;
}

fn isPublicHost(host: Text) bool {
    if (parseIp(host)) |ip| return isPublicAddress(ip);
    const name = std.mem.trimEnd(u8, host, ".");
    const last = name[(std.mem.findScalarLast(u8, name, '.') orelse return false) + 1 ..];
    // Some resolvers take `0x7f.1` for an address.
    if (last.len == 0 or !std.ascii.isAlphabetic(last[0])) return false;
    for ([_]Text{ "localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private", "arpa" }) |local| {
        if (std.ascii.eqlIgnoreCase(last, local)) return false;
    }
    return true;
}

fn isPublicAddress(ip: net.IpAddress) bool {
    switch (ip) {
        .ip4 => |ip4| {
            const b = ip4.bytes;
            return !(b[0] == 0 or b[0] == 10 or b[0] == 127 or b[0] >= 224 or
                b[0] == 100 and b[1] & 0xc0 == 64 or
                b[0] == 169 and b[1] == 254 or
                b[0] == 172 and b[1] & 0xf0 == 16 or
                b[0] == 192 and (b[1] == 168 or b[1] == 0 and (b[2] == 0 or b[2] == 2)) or
                b[0] == 198 and (b[1] & 0xfe == 18 or b[1] == 51 and b[2] == 100) or
                b[0] == 203 and b[1] == 0 and b[2] == 113);
        },
        .ip6 => |ip6| {
            const b = ip6.bytes;
            // Addresses that carry an older one, mapped or translated.
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff or std.mem.startsWith(u8, &b, &.{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 }))
                return isPublicAddress(.{ .ip4 = .{ .bytes = b[12..16].*, .port = 0 } });
            // Of all the others only 2000::/3 is in use, without 2002::/16, Teredo and the documentation.
            return b[0] & 0xe0 == 0x20 and !(b[0] == 0x20 and (b[1] == 0x02 or b[1] == 0x01 and (b[2] == 0 and b[3] == 0 or b[2] == 0x0d and b[3] == 0xb8)));
        },
    }
}

pub const Resolved = enum { safe, unsafe, unknown };

/// Whether every address behind the name is public too.
/// ponytail: the connection looks the name up again, so a name server that changes its answer in between
/// gets past this, and only the certificate stops it. Pin the address once `HttpClient` can take one.
pub fn resolvesSafely(io: std.Io, url: Text, kind: Kind, policy: Policy) error{Canceled}!Resolved {
    if (policy == .allow_loopback) return .safe;
    var normalized: [2 * matrix.discovery.max_base_url_bytes]u8 = undefined;
    const address = addressOf(normalize(url, kind, &normalized) orelse return .unsafe) orelse return .unsafe;
    if (parseIp(address.host)) |ip| return if (isPublicAddress(ip)) .safe else .unsafe;
    const name = net.HostName.init(address.host) catch return .unsafe;
    var buffer: [32]net.HostName.LookupResult = undefined;
    var results: std.Io.Queue(net.HostName.LookupResult) = .init(&buffer);
    var lookup = io.async(net.HostName.lookup, .{ name, io, &results, net.HostName.LookupOptions{ .port = address.port } });
    defer lookup.cancel(io) catch {};
    var found: Resolved = .unknown;
    while (results.getOne(io)) |result| switch (result) {
        .address => |ip| found = if (!isPublicAddress(ip)) return .unsafe else .safe,
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    }
    return found;
}
