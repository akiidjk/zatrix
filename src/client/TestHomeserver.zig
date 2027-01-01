//! Loopback homeserver for the tests of this directory. It stores device keys, to-device messages,
//! rooms, key backups, account data and media, and never understands what it stores.
const std = @import("std");
const session_mod = @import("../session.zig");
const TestHomeserver = @This();
const TestServer = session_mod.TestServer;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Text = []const u8;
const gpa = std.heap.c_allocator;

const client_path = "/_matrix/client/v3/";

server: TestServer = undefined,
mutex: std.Io.Mutex = .init,
arena: std.heap.ArenaAllocator = .init(gpa),
/// Access tokens are `tok-<device>`.
users: std.StringArrayHashMapUnmanaged(Text) = .empty,
devices: std.ArrayList(Device) = .empty,
identities: std.StringArrayHashMapUnmanaged(ObjectMap) = .empty,
to_device: std.ArrayList(struct { device: Text, event: Value }) = .empty,
rooms: std.ArrayList(Room) = .empty,
events: std.ArrayList(Event) = .empty,
/// State set after the start, besides the joined members of `rooms`. The latest of a key wins.
state: std.ArrayList(struct { room: Text, value: Value }) = .empty,
/// Contents of `m.receipt`, each sent with one sync.
receipts: std.ArrayList(struct { room: Text, content: Value }) = .empty,
account_data: std.StringArrayHashMapUnmanaged(Value) = .empty,
aliases: std.StringHashMapUnmanaged(Text) = .empty,
profiles: std.StringArrayHashMapUnmanaged(ObjectMap) = .empty,
backups: std.ArrayList(Backup) = .empty,
media: std.ArrayList(struct { bytes: Text, content_type: Text }) = .empty,
/// What it answers instead of the media itself if asked for a thumbnail.
thumbnail: ?struct { bytes: Text, content_type: Text = "image/png" } = null,
max_upload: usize = 1024 * 1024,
/// Index of the registered device that the next password sign-in gets.
login_device: usize = 0,
/// Content of `m.push_rules`, sent with every first sync.
push_rules: ?Text = null,
/// The count of new messages in one room, in every sync.
unread: ?struct { room: Text, count: u32 } = null,
/// Account password, asked for when an identity is replaced.
password: Text = "synthetic-password",
/// Grows with every change of device or cross-signing keys.
key_changes: usize = 0,
/// "METHOD target" and body of every request.
log: std.ArrayList(Text) = .empty,
bodies: std.ArrayList(Text) = .empty,
/// Answers the next `count` requests whose log line contains `match`, with `after` once they took effect.
fault: ?struct { match: Text, status: Text, body: Text = "{}", count: usize = 1, after: bool = false } = null,
/// Events per room in a first sync. The rest needs `/messages`, which answers with pages of two.
first_sync_limit: ?usize = null,
/// Changes of the state are events in the timeline too, as on a real server.
state_in_timeline: bool = false,
/// When the next changes of the state happen, in milliseconds.
state_ts: i64 = 1,
/// What `preview_url` says, by address.
link_previews: std.StringHashMapUnmanaged(Text) = .empty,
/// Body of every answer of the user directory.
directory: Text = "{\"results\":[]}",
/// Direct chats that `sender` invited `user` to. They end once the user joins.
invites: std.ArrayList(struct {
    room: Text,
    sender: Text,
    user: Text,
    is_direct: bool = true,
    /// Other events of the stripped state, as a JSON array.
    state: Text = "[]",
}) = .empty,
/// Room that everybody was removed from.
left: ?Text = null,
/// Delays media downloads.
hold_media: std.atomic.Value(bool) = .init(false),
/// Delays requests matching `hold_method` (if set) and `hold_target` while `hold_request` is true.
hold_request: std.atomic.Value(bool) = .init(false),
hold_method: ?Text = null,
hold_target: Text = "",
/// JSON objects that `/devices` merges into its entries, by device.
device_info: std.StringArrayHashMapUnmanaged(Text) = .empty,
/// The stage that a removal of devices, a new password and the end of an account ask for. Null for none.
removal_stage: ?Text = "m.login.password",
/// The JSON object of the parameters of that stage.
removal_params: Text = "{}",
/// What the end of an account says about email addresses and phone numbers.
unbind_result: Text = "success",
/// Whether the server knows who is online. Without it, it refuses to say.
has_presence: bool = false,
/// Contents of `m.presence` by user, and of all events about it.
statuses: std.StringArrayHashMapUnmanaged(Value) = .empty,
presence_events: std.ArrayList(Value) = .empty,
/// The user finished the stage in the browser.
browser_done: bool = false,
/// The answer of `/auth_metadata`. Null for a server without OAuth 2.0.
auth_metadata: ?Text = null,
/// What `/voip/turnServer` answers. An empty object for a server without a relay.
turn_server: Text = "{}",
/// What `GET /login` lists.
login_flows: Text = "[{\"type\":\"m.login.password\"}]",
/// The sign-in that the user allowed in the browser, whose code the token endpoint takes once.
grant: ?struct { code: Text, challenge: Text, redirect_uri: Text, device: Text } = null,
/// The sign-in of a device that another one approves (RFC 8628).
device_login: ?DeviceLogin = null,
/// How often a poll for its tokens is told to slow down first.
slow_downs: usize = 0,
/// Where two devices meet for a QR code (MSC4108).
rendezvous: ?struct { payload: Text = "", revision: usize = 0 } = null,
/// The email addresses and phone numbers of the account, by address, with their medium.
contacts: std.StringArrayHashMapUnmanaged(Text) = .empty,
/// The address that waits until its user has shown that it is theirs.
unproven: ?struct { client_secret: Text, medium: Text, address: Text, proven: bool = false } = null,
/// Whether a phone number needs the code of a message. Without it, the server has a page for that.
sends_codes: bool = true,
/// Counts the refresh tokens of OAuth 2.0. Only the latest one, `ref-<device>-<count>`, is valid.
rotation: usize = 0,

const Device = struct { user: Text, device: Text, keys: Value, one_time_keys: ObjectMap = .empty };
const Event = struct { room: Text, value: Value, transaction_id: Text };
const Backup = struct { info: ObjectMap, rooms: ObjectMap = .empty };
pub const Room = struct { id: Text, encrypted: bool, members: []const Text };

pub fn start(self: *TestHomeserver, rooms: []const Room) !void {
    self.* = .{};
    try self.rooms.appendSlice(self.arena.allocator(), rooms);
    try self.server.start(std.testing.io, unused);
    self.server.request_handler = handle;
}

pub fn deinit(self: *TestHomeserver) void {
    self.server.deinit();
    self.arena.deinit();
}

pub fn register(self: *TestHomeserver, user: Text, device: Text) !void {
    try self.users.put(self.arena.allocator(), device, user);
}

/// Adds a message that another user sent.
pub fn receiveMessage(self: *TestHomeserver, room: Text, sender: Text, content: Text) !void {
    try self.receive(room, sender, "m.room.message", content);
}

/// Adds an event of any type to the timeline.
pub fn receive(self: *TestHomeserver, room: Text, sender: Text, kind: Text, content: Text) !void {
    try self.receiveAt(1, room, sender, kind, content);
}

/// The same with the time in milliseconds that the server had it.
pub fn receiveAt(self: *TestHomeserver, ts: i64, room: Text, sender: Text, kind: Text, content: Text) !void {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    const a = self.arena.allocator();
    const event_id = try std.fmt.allocPrint(a, "$event{d}", .{self.events.items.len});
    try self.events.append(a, .{ .room = room, .transaction_id = event_id, .value = try toValue(a, .{
        .type = kind,
        .sender = sender,
        .event_id = event_id,
        .origin_server_ts = ts,
        .content = try parse(a, content),
    }) });
}

/// Adds the content of an `m.receipt` event.
pub fn receiveReceipt(self: *TestHomeserver, room: Text, content: Text) !void {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    const a = self.arena.allocator();
    try self.receipts.append(a, .{ .room = room, .content = try parse(a, try a.dupe(u8, content)) });
}

/// Another client of the user, or the server, says how they are.
pub fn receivePresence(self: *TestHomeserver, user: Text, content: Text) !void {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    const a = self.arena.allocator();
    try self.setStatus(user, try parse(a, try a.dupe(u8, content)));
}

fn setStatus(self: *TestHomeserver, user: Text, content: Value) !void {
    const a = self.arena.allocator();
    try self.statuses.put(a, user, content);
    try self.presence_events.append(a, try toValue(a, .{ .type = "m.presence", .sender = user, .content = content }));
}

/// What others see of the user.
pub fn seenAs(self: *TestHomeserver, user: Text) Text {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    return self.statuses.get(user).?.object.get("presence").?.string;
}

/// Sets a state event of the room, as another user would.
pub fn setState(self: *TestHomeserver, room: Text, kind: Text, state_key: Text, sender: Text, content: Text) !void {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    const a = self.arena.allocator();
    const event_id = try self.addState(room, kind, state_key, sender, try parse(a, try a.dupe(u8, content)));
    if (self.state_in_timeline) try self.events.append(a, .{ .room = room, .transaction_id = event_id, .value = self.state.items[self.state.items.len - 1].value });
}

fn addState(self: *TestHomeserver, room: Text, kind: Text, state_key: Text, sender: Text, content: Value) !Text {
    const a = self.arena.allocator();
    const event_id = try std.fmt.allocPrint(a, "$state{d}", .{self.state.items.len});
    try self.state.append(a, .{ .room = try a.dupe(u8, room), .value = try toValue(a, .{
        .type = try a.dupe(u8, kind),
        .state_key = try a.dupe(u8, state_key),
        .sender = try a.dupe(u8, sender),
        .event_id = event_id,
        .origin_server_ts = self.state_ts,
        .content = content,
    }) });
    return event_id;
}

pub fn addMedia(self: *TestHomeserver, bytes: Text) !Text {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    const a = self.arena.allocator();
    try self.media.append(a, .{ .bytes = bytes, .content_type = "image/png" });
    return std.fmt.allocPrint(a, "mxc://matrix.test/media{d}", .{self.media.items.len - 1});
}

/// Counts requests whose log line contains `part`.
pub fn count(self: *TestHomeserver, part: Text) usize {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    var total: usize = 0;
    for (self.log.items) |line| total += @intFromBool(std.mem.find(u8, line, part) != null);
    return total;
}

pub fn expectNeverReceived(self: *TestHomeserver, secret: Text) !void {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    for (self.bodies.items) |body| try std.testing.expect(std.mem.find(u8, body, secret) == null);
    for (self.log.items) |line| try std.testing.expect(std.mem.find(u8, line, secret) == null);
}

pub const DeviceLogin = struct { device: Text, state: enum { waiting, allowed, denied } = .waiting };

pub const user_code = "SYNTH-CODE";
pub const link_page = "https://matrix.test/link";

/// What the user does on the page.
pub fn decide(self: *TestHomeserver, state: @FieldType(DeviceLogin, "state")) void {
    self.mutex.lockUncancelable(self.server.io);
    defer self.mutex.unlock(self.server.io);
    self.device_login.?.state = state;
}

fn meet(self: *TestHomeserver, request: TestServer.Request, bytes: Text) !TestServer.Reply {
    const a = self.arena.allocator();
    // Whoever has the address could read them.
    if (request.auth.len > 0) return error.UnexpectedCredentials;
    if (bytes.len > 4096) return error.PayloadTooLarge;
    if (std.mem.eql(u8, request.method, "POST")) {
        self.rendezvous = .{ .payload = bytes };
        var url: [64]u8 = undefined;
        const address = try std.fmt.allocPrint(a, "{{\"url\":\"{s}/rendezvous/synthetic\"}}", .{try self.server.baseUrl(&url)});
        return .{ .status = "201 Created", .body = address, .etag = "\"0\"" };
    }
    const session = if (self.rendezvous) |*session| session else return not_found;
    if (std.mem.eql(u8, request.method, "DELETE")) {
        self.rendezvous = null;
        return .{ .status = "204 No Content", .body = "" };
    }
    const etag = try std.fmt.allocPrint(a, "\"{d}\"", .{session.revision});
    if (std.mem.eql(u8, request.method, "GET")) {
        if (std.mem.eql(u8, request.if_none_match, etag)) return .{ .status = "304 Not Modified", .body = "", .etag = etag };
        return .{ .status = "200 OK", .body = session.payload, .content_type = "text/plain", .etag = etag };
    }
    if (!std.mem.eql(u8, request.if_match, etag)) return .{ .status = "412 Precondition Failed", .body = "{}", .etag = etag };
    session.* = .{ .payload = bytes, .revision = session.revision + 1 };
    return .{ .status = "202 Accepted", .body = "", .etag = try std.fmt.allocPrint(a, "\"{d}\"", .{session.revision}) };
}

/// Makes this a server with OAuth 2.0. Its own address has all the endpoints.
pub fn enableOAuth(self: *TestHomeserver) !void {
    var url: [64]u8 = undefined;
    const base = try self.server.baseUrl(&url);
    self.auth_metadata = try std.fmt.allocPrint(self.arena.allocator(),
        \\{{"issuer":"{0s}/","authorization_endpoint":"{0s}/oauth/authorize","token_endpoint":"{0s}/oauth/token",
        \\"revocation_endpoint":"{0s}/oauth/revoke","registration_endpoint":"{0s}/oauth/register","device_authorization_endpoint":"{0s}/oauth/device",
        \\"response_types_supported":["code"],"grant_types_supported":["authorization_code","refresh_token","urn:ietf:params:oauth:grant-type:device_code"],"code_challenge_methods_supported":["S256"]}}
    , .{base});
}

fn oauth(self: *TestHomeserver, endpoint: Text, bytes: Text) !TestServer.Reply {
    const a = self.arena.allocator();
    if (std.mem.eql(u8, endpoint, "register")) return .{ .status = "201 Created", .body = "{\"client_id\":\"synthetic-client\"}" };
    if (std.mem.eql(u8, endpoint, "revoke")) return empty;
    const bad_grant: TestServer.Reply = .{ .status = "400 Bad Request", .body = "{\"error\":\"invalid_grant\"}" };
    if (!std.mem.eql(u8, try formValue(a, bytes, "client_id"), "synthetic-client")) return .{ .status = "401 Unauthorized", .body = "{\"error\":\"invalid_client\"}" };
    if (std.mem.eql(u8, endpoint, "device")) {
        const scope = try formValue(a, bytes, "scope");
        self.device_login = .{ .device = scope[(std.mem.findLast(u8, scope, ":") orelse return error.NoDevice) + 1 ..] };
        return .{ .status = "200 OK", .body = "{\"device_code\":\"synthetic-device-code\",\"user_code\":\"" ++ user_code ++ "\",\"verification_uri\":\"" ++ link_page ++
            "\",\"verification_uri_complete\":\"" ++ link_page ++ "?code=" ++ user_code ++ "\",\"expires_in\":600,\"interval\":1}" };
    }
    const grant_type = try formValue(a, bytes, "grant_type");
    const device = if (std.mem.eql(u8, grant_type, "urn:ietf:params:oauth:grant-type:device_code")) device: {
        const waiting = self.device_login orelse return bad_grant;
        if (!std.mem.eql(u8, try formValue(a, bytes, "device_code"), "synthetic-device-code")) return bad_grant;
        if (self.slow_downs > 0) {
            self.slow_downs -= 1;
            return .{ .status = "400 Bad Request", .body = "{\"error\":\"slow_down\"}" };
        }
        switch (waiting.state) {
            .waiting => return .{ .status = "400 Bad Request", .body = "{\"error\":\"authorization_pending\"}" },
            .denied => return .{ .status = "400 Bad Request", .body = "{\"error\":\"access_denied\"}" },
            .allowed => {},
        }
        self.device_login = null;
        try self.register(self.users.values()[0], waiting.device);
        break :device waiting.device;
    } else if (std.mem.eql(u8, grant_type, "authorization_code")) device: {
        const grant = self.grant orelse return bad_grant;
        self.grant = null;
        const challenge = try @import("matrix").oauth.pkceChallenge(try formValue(a, bytes, "code_verifier"));
        if (!std.mem.eql(u8, grant.code, try formValue(a, bytes, "code")) or !std.mem.eql(u8, grant.challenge, &challenge) or
            !std.mem.eql(u8, grant.redirect_uri, try formValue(a, bytes, "redirect_uri"))) return bad_grant;
        break :device grant.device;
    } else device: {
        const token = try formValue(a, bytes, "refresh_token");
        const latest = try std.fmt.allocPrint(a, "-{d}", .{self.rotation});
        if (!std.mem.startsWith(u8, token, "ref-") or !std.mem.endsWith(u8, token, latest)) return bad_grant;
        break :device token["ref-".len .. token.len - latest.len];
    };
    self.rotation += 1;
    return reply(a, .{
        .access_token = try std.mem.concat(a, u8, &.{ "tok-", device }),
        .token_type = "Bearer",
        .expires_in = 3600,
        .refresh_token = try std.fmt.allocPrint(a, "ref-{s}-{d}", .{ device, self.rotation }),
    });
}

/// The decoded value of a field in a form or query, or nothing.
pub fn formValue(a: std.mem.Allocator, form: Text, name: Text) !Text {
    var pairs = std.mem.splitScalar(u8, form, '&');
    while (pairs.next()) |pair| {
        const value = std.mem.cutPrefix(u8, pair, name) orelse continue;
        if (std.mem.startsWith(u8, value, "=")) return std.Uri.percentDecodeInPlace(try a.dupe(u8, value[1..]));
    }
    return "";
}

fn unused(_: *TestServer, _: Text, _: Text, _: Text) TestServer.Reply {
    unreachable;
}

const not_found: TestServer.Reply = .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"none\"}" };
const forbidden: TestServer.Reply = .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
const empty: TestServer.Reply = .{ .status = "200 OK", .body = "{}" };

fn handle(server: *TestServer, request: TestServer.Request) TestServer.Reply {
    const self: *TestHomeserver = @fieldParentPtr("server", server);
    while (self.hold_media.load(.acquire) and std.mem.find(u8, request.target, "/media/download/") != null) {
        std.Io.sleep(server.io, .fromMilliseconds(1), .awake) catch break;
    }
    while (self.hold_request.load(.acquire) and self.hold_target.len > 0 and
        (self.hold_method == null or std.mem.eql(u8, request.method, self.hold_method.?)) and
        std.mem.find(u8, request.target, self.hold_target) != null)
    {
        std.Io.sleep(server.io, .fromMilliseconds(1), .awake) catch break;
    }
    self.mutex.lockUncancelable(server.io);
    defer self.mutex.unlock(server.io);
    return self.answer(request) catch |err| {
        std.debug.print("test homeserver: {s} {s}: {t}\n", .{ request.method, request.target, err });
        return .{ .status = "500 Internal Server Error", .body = "{}" };
    };
}

fn answer(self: *TestHomeserver, request: TestServer.Request) !TestServer.Reply {
    const a = self.arena.allocator();
    const target = try a.dupe(u8, request.target);
    const line = try std.fmt.allocPrint(a, "{s} {s}", .{ request.method, target });
    try self.log.append(a, line);
    const bytes = try a.dupe(u8, request.body);
    try self.bodies.append(a, bytes);
    if (self.fault) |*fault| if (fault.count > 0 and std.mem.find(u8, line, fault.match) != null) {
        fault.count -= 1;
        if (fault.after) _ = try self.route(request, target, bytes);
        return .{ .status = fault.status, .body = fault.body };
    };
    return self.route(request, target, bytes);
}

fn route(self: *TestHomeserver, request: TestServer.Request, target: []u8, bytes: Text) !TestServer.Reply {
    const a = self.arena.allocator();
    const is_get = std.mem.eql(u8, request.method, "GET");
    if (std.mem.endsWith(u8, target, "/refresh")) {
        const old = (try parse(a, bytes)).object.get("refresh_token").?.string;
        return reply(a, .{ .access_token = try std.mem.concat(a, u8, &.{ "tok-", old["ref-".len..] }), .refresh_token = old });
    }
    if (std.mem.cutPrefix(u8, target, "/oauth/")) |endpoint| return self.oauth(endpoint, bytes);
    if (std.mem.eql(u8, target, "/_matrix/client/unstable/org.matrix.msc4108/rendezvous") or std.mem.eql(u8, target, "/rendezvous/synthetic")) return self.meet(request, bytes);
    if (is_get and std.mem.endsWith(u8, target, "/login")) return reply(a, .{ .flows = try parse(a, self.login_flows) });
    if (std.mem.endsWith(u8, target, "/login")) {
        // The password sign-in of the UI tests.
        const device = self.users.keys()[self.login_device];
        return reply(a, .{
            .user_id = self.users.values()[self.login_device],
            .device_id = device,
            .access_token = try std.mem.concat(a, u8, &.{ "tok-", device }),
        });
    }
    if (std.mem.eql(u8, target, "/_matrix/client/v1/auth_metadata")) {
        return if (self.auth_metadata) |body| .{ .status = "200 OK", .body = body } else .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_UNRECOGNIZED\",\"error\":\"none\"}" };
    }
    if (std.mem.cutPrefix(u8, target, "/_matrix/client/v3/account/3pid/")) |rest| if (std.mem.endsWith(u8, rest, "/requestToken")) return self.requestToken(request, rest, bytes);
    if (std.mem.eql(u8, target, "/sms/submit")) {
        if (request.auth.len > 0) return error.UnexpectedCredentials;
        const sent = (try parse(a, bytes)).object;
        const waiting = if (self.unproven) |*waiting| waiting else return error.NothingToProve;
        if (!std.mem.eql(u8, sent.get("sid").?.string, "synthetic-sid") or !std.mem.eql(u8, sent.get("client_secret").?.string, waiting.client_secret)) return error.OtherValidation;
        if (!std.mem.eql(u8, sent.get("token").?.string, "123456")) return .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_NO_VALID_SESSION\",\"error\":\"synthetic\"}" };
        waiting.proven = true;
        return .{ .status = "200 OK", .body = "{\"success\":true}" };
    }
    if (std.mem.eql(u8, target, "/_matrix/client/versions")) {
        return .{ .status = "200 OK", .body = "{\"versions\":[\"v1.19\"]}" };
    }
    const prefix = "Bearer tok-";
    if (!std.mem.startsWith(u8, request.auth, prefix)) return error.MissingToken;
    const device = try a.dupe(u8, request.auth[prefix.len..]);
    const user = self.users.get(device) orelse return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"synthetic\"}" };

    if (std.mem.startsWith(u8, target, "/_matrix/media/v3/upload")) {
        try self.media.append(a, .{ .bytes = bytes, .content_type = "image/png" });
        return reply(a, .{ .content_uri = try std.fmt.allocPrint(a, "mxc://matrix.test/media{d}", .{self.media.items.len - 1}) });
    }
    if (std.mem.endsWith(u8, target, "/voip/turnServer")) return .{ .status = "200 OK", .body = self.turn_server };
    if (std.mem.eql(u8, target, "/_matrix/client/v1/media/config")) return reply(a, .{ .@"m.upload.size" = self.max_upload });
    for ([_]Text{ "/_matrix/client/v1/media/download/matrix.test/media", "/_matrix/client/v1/media/thumbnail/matrix.test/media" }) |path| {
        if (!std.mem.startsWith(u8, target, path)) continue;
        if (self.thumbnail) |small| if (std.mem.find(u8, path, "/thumbnail/") != null) return .{ .status = "200 OK", .body = small.bytes, .content_type = small.content_type };
        const digits = std.mem.sliceTo(target[path.len..], '?');
        const stored = self.media.items[try std.fmt.parseInt(usize, digits, 10)];
        return .{ .status = "200 OK", .body = stored.bytes, .content_type = stored.content_type };
    }

    const preview_path = "/_matrix/client/v1/media/preview_url?url=";
    if (std.mem.startsWith(u8, target, preview_path)) {
        const url = std.Uri.percentDecodeInPlace(try a.dupe(u8, target[preview_path.len..]));
        return .{ .status = "200 OK", .body = self.link_previews.get(url) orelse return not_found };
    }

    const body: Value = if (bytes.len == 0) .null else try parse(a, bytes);
    if (std.mem.find(u8, target, "/hierarchy")) |end| {
        const v1 = "/_matrix/client/v1/rooms/";
        if (!std.mem.startsWith(u8, target, v1)) return error.UnexpectedTarget;
        return self.hierarchy(std.Uri.percentDecodeInPlace(target[v1.len..end]));
    }
    if (!std.mem.startsWith(u8, target, client_path)) return error.UnexpectedTarget;
    const path = target[client_path.len..];
    if (std.mem.eql(u8, path, "logout")) return empty;
    if (std.mem.eql(u8, path, "devices")) return self.listDevices(user);
    if (std.mem.startsWith(u8, path, "devices/")) {
        const id = std.Uri.percentDecodeInPlace(try a.dupe(u8, path["devices/".len..]));
        if (!std.mem.eql(u8, self.users.get(id) orelse "", user)) return not_found;
        if (is_get) return reply(a, .{ .device_id = id });
        var info = if (self.device_info.get(id)) |known| (try parse(a, known)).object else ObjectMap.empty;
        try info.put(a, "display_name", body.object.get("display_name").?);
        try self.device_info.put(a, id, try std.json.Stringify.valueAlloc(a, Value{ .object = info }, .{}));
        return empty;
    }
    if (std.mem.eql(u8, path, "delete_devices")) return self.removeDevices(user, body);
    if (std.mem.eql(u8, path, "account/password")) return self.changePassword(user, device, body);
    if (std.mem.startsWith(u8, path, "account/3pid")) return self.changeContacts(path, body);
    if (std.mem.eql(u8, path, "account/deactivate")) {
        if (try self.askUser(body)) |asked| return asked;
        self.signOut(user, null);
        return reply(a, .{ .id_server_unbind_result = self.unbind_result });
    }
    if (std.mem.startsWith(u8, path, "presence/")) {
        const shown = std.Uri.percentDecodeInPlace(try a.dupe(u8, path["presence/".len .. path.len - "/status".len]));
        if (!self.has_presence) return not_found;
        if (is_get) return reply(a, self.statuses.get(shown) orelse return forbidden);
        if (!std.mem.eql(u8, shown, user)) return forbidden;
        try self.setStatus(user, body);
        return empty;
    }
    if (std.mem.startsWith(u8, path, "account/whoami")) return reply(a, .{ .user_id = user, .device_id = device });
    if (std.mem.startsWith(u8, path, "sync")) return self.sync(user, device, path);
    if (std.mem.eql(u8, path, "keys/upload")) return self.uploadKeys(user, device, body);
    if (std.mem.eql(u8, path, "keys/query")) return self.queryKeys(body);
    if (std.mem.eql(u8, path, "keys/claim")) return self.claimKeys(body);
    if (std.mem.eql(u8, path, "keys/device_signing/upload")) return self.uploadIdentity(user, body);
    if (std.mem.eql(u8, path, "keys/signatures/upload")) return self.uploadSignatures(body);
    if (std.mem.startsWith(u8, path, "sendToDevice/")) return self.sendToDevice(user, path, body);
    if (std.mem.startsWith(u8, path, "room_keys/")) return self.roomKeys(request.method, path["room_keys/".len..], body);
    if (std.mem.startsWith(u8, path, "user/")) {
        if (!is_get) {
            // Null for a tag that was taken away.
            try self.account_data.put(a, path, if (std.mem.eql(u8, request.method, "DELETE")) .null else body);
            return empty;
        }
        return reply(a, self.account_data.get(path) orelse return not_found);
    }
    if (std.mem.eql(u8, path, "user_directory/search")) return .{ .status = "200 OK", .body = self.directory };
    if (std.mem.startsWith(u8, path, "directory/room/")) {
        const alias = std.Uri.percentDecodeInPlace(try a.dupe(u8, path["directory/room/".len..]));
        if (is_get) return reply(a, .{ .room_id = self.aliases.get(alias) orelse return not_found, .servers = &[_]Text{"matrix.test"} });
        const entry = try self.aliases.getOrPut(a, alias);
        if (entry.found_existing) return .{ .status = "409 Conflict", .body = "{\"errcode\":\"M_UNKNOWN\",\"error\":\"taken\"}" };
        entry.value_ptr.* = body.object.get("room_id").?.string;
        return empty;
    }
    if (std.mem.eql(u8, path, "createRoom")) return self.createRoom(user, body);
    if (std.mem.startsWith(u8, path, "join/")) {
        const id = std.Uri.percentDecodeInPlace(try a.dupe(u8, std.mem.sliceTo(path["join/".len..], '?')));
        for (self.invites.items, 0..) |entry, index| if (std.mem.eql(u8, entry.room, id) and std.mem.eql(u8, entry.user, user)) {
            _ = self.invites.orderedRemove(index);
            try self.rooms.append(a, .{ .id = entry.room, .encrypted = false, .members = try a.dupe(Text, &.{ entry.sender, user }) });
            // A sync may have passed the earlier state. The one after joining has all of it.
            for (0..self.state.items.len) |known| {
                const event = self.state.items[known];
                if (std.mem.eql(u8, event.room, id)) try self.state.append(a, event);
            }
            for ([_]Text{ entry.sender, user }) |member| _ = try self.addState(id, "m.room.member", member, member, try toValue(a, .{ .membership = "join" }));
            return reply(a, .{ .room_id = id });
        };
        return not_found;
    }
    if (std.mem.startsWith(u8, path, "profile/")) {
        // By user, then by field.
        const end = std.mem.findScalarPos(u8, path, "profile/".len, '/') orelse path.len;
        const entry = try self.profiles.getOrPut(a, path[0..end]);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        if (is_get) return reply(a, Value{ .object = entry.value_ptr.* });
        const field = path[end + 1 ..];
        if (std.mem.eql(u8, request.method, "DELETE")) {
            _ = entry.value_ptr.orderedRemove(field);
        } else try entry.value_ptr.put(a, field, body.object.get(field).?);
        return empty;
    }
    if (std.mem.startsWith(u8, path, "users/") and std.mem.endsWith(u8, path, "/report")) {
        const reported = std.Uri.percentDecodeInPlace(try a.dupe(u8, path["users/".len .. path.len - "/report".len]));
        for (self.rooms.items) |room| for (room.members) |member| if (std.mem.eql(u8, member, reported)) return empty;
        return not_found;
    }
    if (std.mem.startsWith(u8, path, "rooms/")) return self.roomRequest(request.method, user, device, path["rooms/".len..], body);
    return error.UnexpectedTarget;
}

fn listDevices(self: *TestHomeserver, user: Text) !TestServer.Reply {
    const a = self.arena.allocator();
    var list: std.ArrayList(Value) = .empty;
    for (self.users.keys(), self.users.values()) |id, owner| {
        if (!std.mem.eql(u8, owner, user)) continue;
        var entry = if (self.device_info.get(id)) |known| (try parse(a, known)).object else ObjectMap.empty;
        try entry.put(a, "device_id", .{ .string = id });
        try list.append(a, .{ .object = entry });
    }
    return reply(a, .{ .devices = list.items });
}

/// Null once the user did what the server asks for.
fn askUser(self: *TestHomeserver, body: Value) !?TestServer.Reply {
    const a = self.arena.allocator();
    if (self.removal_stage) |stage| {
        const done = if (body.object.get("auth")) |auth| done: {
            if (!std.mem.eql(u8, auth.object.get("session").?.string, "uia")) return error.UnknownSession;
            const kind = auth.object.get("type") orelse break :done self.browser_done;
            if (!std.mem.eql(u8, kind.string, stage)) return error.UnexpectedStage;
            break :done if (auth.object.get("password")) |password| std.mem.eql(u8, password.string, self.password) else std.mem.eql(u8, stage, "m.login.dummy");
        } else false;
        if (!done) return .{ .status = "401 Unauthorized", .body = try std.fmt.allocPrint(a, "{{{s}\"flows\":[{{\"stages\":[\"{s}\"]}}],\"params\":{{\"{s}\":{s}}},\"session\":\"uia\"}}", .{
            if (body.object.get("auth") != null) "\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"," else "",
            stage,
            stage,
            self.removal_params,
        }) };
    }
    return null;
}

fn signOut(self: *TestHomeserver, user: Text, kept: ?Text) void {
    var index = self.users.count();
    while (index > 0) {
        index -= 1;
        if (std.mem.eql(u8, self.users.values()[index], user) and !std.mem.eql(u8, self.users.keys()[index], kept orelse "")) self.users.orderedRemoveAt(index);
    }
}

/// Like Synapse, it looks at the new password first.
fn changePassword(self: *TestHomeserver, user: Text, device: Text, body: Value) !TestServer.Reply {
    const password = body.object.get("new_password").?.string;
    if (password.len < 8) return .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_WEAK_PASSWORD\",\"error\":\"synthetic\"}" };
    if (try self.askUser(body)) |asked| return asked;
    self.password = password;
    if (body.object.get("logout_devices").?.bool) self.signOut(user, device);
    return empty;
}

fn requestToken(self: *TestHomeserver, request: TestServer.Request, path: Text, bytes: Text) !TestServer.Reply {
    const a = self.arena.allocator();
    if (request.auth.len > 0) return error.UnexpectedCredentials;
    const body = (try parse(a, bytes)).object;
    const is_email = std.mem.startsWith(u8, path, "email/");
    const address = if (is_email) body.get("email").?.string else number: {
        // `+39` is all that this server knows.
        if (!std.mem.eql(u8, body.get("country").?.string, "IT")) return error.UnknownCountry;
        break :number try std.mem.concat(a, u8, &.{ "39", body.get("phone_number").?.string });
    };
    if (self.contacts.contains(address)) return .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_THREEPID_IN_USE\",\"error\":\"synthetic\"}" };
    self.unproven = .{ .client_secret = body.get("client_secret").?.string, .medium = if (is_email) "email" else "msisdn", .address = address };
    if (is_email or !self.sends_codes) return .{ .status = "200 OK", .body = "{\"sid\":\"synthetic-sid\"}" };
    var url: [64]u8 = undefined;
    return reply(a, .{ .sid = "synthetic-sid", .submit_url = try std.mem.concat(a, u8, &.{ try self.server.baseUrl(&url), "/sms/submit" }) });
}

fn changeContacts(self: *TestHomeserver, path: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    if (std.mem.eql(u8, path, "account/3pid")) {
        var list: std.ArrayList(Value) = .empty;
        for (self.contacts.keys(), self.contacts.values()) |address, medium| {
            try list.append(a, try toValue(a, .{ .medium = medium, .address = address, .validated_at = 1, .added_at = 1 }));
        }
        return reply(a, .{ .threepids = list.items });
    }
    if (std.mem.eql(u8, path, "account/3pid/delete")) {
        _ = self.contacts.orderedRemove(body.object.get("address").?.string);
        return reply(a, .{ .id_server_unbind_result = self.unbind_result });
    }
    if (!std.mem.eql(u8, path, "account/3pid/add")) return error.UnexpectedTarget;
    if (try self.askUser(body)) |asked| return asked;
    const waiting = self.unproven orelse return error.NothingToProve;
    if (!std.mem.eql(u8, body.object.get("client_secret").?.string, waiting.client_secret) or !std.mem.eql(u8, body.object.get("sid").?.string, "synthetic-sid")) return error.OtherValidation;
    if (!waiting.proven) return .{ .status = "400 Bad Request", .body = "{\"errcode\":\"M_THREEPID_AUTH_FAILED\",\"error\":\"synthetic\"}" };
    self.unproven = null;
    try self.contacts.put(a, waiting.address, waiting.medium);
    return empty;
}

fn removeDevices(self: *TestHomeserver, user: Text, body: Value) !TestServer.Reply {
    if (try self.askUser(body)) |asked| return asked;
    for (body.object.get("devices").?.array.items) |id| {
        if (std.mem.eql(u8, self.users.get(id.string) orelse "", user)) _ = self.users.orderedRemove(id.string);
    }
    return empty;
}

/// The Space and the rooms it lists (including nested sub-spaces), all on one page.
fn hierarchy(self: *TestHomeserver, space: Text) !TestServer.Reply {
    const a = self.arena.allocator();
    var ids: std.ArrayList(Text) = .empty;
    try ids.append(a, space);
    var head: usize = 0;
    while (head < ids.items.len) : (head += 1) {
        const parent = ids.items[head];
        next: for (self.state.items) |event| {
            if (!std.mem.eql(u8, event.room, parent) or !std.mem.eql(u8, event.value.object.get("type").?.string, "m.space.child")) continue;
            const child = event.value.object.get("state_key").?.string;
            for (ids.items) |known| if (std.mem.eql(u8, known, child)) continue :next;
            if (self.stateContent(parent, "m.space.child", child).?.object.count() > 0) try ids.append(a, child);
        }
    }
    var page: std.ArrayList(Value) = .empty;
    for (ids.items) |id| {
        const members = for (self.rooms.items) |room| {
            if (std.mem.eql(u8, room.id, id)) break room.members.len;
        } else 0;
        var children: std.ArrayList(Value) = .empty;
        for (self.state.items, 0..) |event, index| {
            const found = event.value.object;
            if (!std.mem.eql(u8, event.room, id) or !std.mem.eql(u8, found.get("type").?.string, "m.space.child")) continue;
            const is_latest = for (self.state.items[index + 1 ..]) |later| {
                if (std.mem.eql(u8, later.room, id) and std.mem.eql(u8, later.value.object.get("type").?.string, "m.space.child") and
                    std.mem.eql(u8, later.value.object.get("state_key").?.string, found.get("state_key").?.string)) break false;
            } else true;
            if (is_latest and found.get("content").?.object.count() > 0) try children.append(a, event.value);
        }
        var entry = try toValue(a, .{ .room_id = id, .num_joined_members = members, .world_readable = false, .guest_can_join = false, .children_state = children.items });
        for ([_][3]Text{
            .{ "name", "m.room.name", "name" },
            .{ "topic", "m.room.topic", "topic" },
            .{ "canonical_alias", "m.room.canonical_alias", "alias" },
            .{ "join_rule", "m.room.join_rules", "join_rule" },
            .{ "avatar_url", "m.room.avatar", "url" },
            .{ "room_type", "m.room.create", "type" },
        }) |field| if (self.stateContent(id, field[1], "")) |content| if (content.object.get(field[2])) |value| try entry.object.put(a, field[0], value);
        try page.append(a, entry);
    }
    return reply(a, .{ .rooms = page.items });
}

fn stateContent(self: *TestHomeserver, room: Text, kind: Text, state_key: Text) ?Value {
    var index = self.state.items.len;
    while (index > 0) {
        index -= 1;
        const event = self.state.items[index];
        const found = event.value.object;
        if (!std.mem.eql(u8, event.room, room) or !std.mem.eql(u8, found.get("type").?.string, kind)) continue;
        if (std.mem.eql(u8, found.get("state_key").?.string, state_key)) return found.get("content");
    }
    return null;
}

fn roomRequest(self: *TestHomeserver, method: Text, user: Text, device: Text, path: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    const slash = std.mem.findScalar(u8, path, '/') orelse return error.UnexpectedTarget;
    const id = std.Uri.percentDecodeInPlace(try a.dupe(u8, path[0..slash]));
    const room = for (self.rooms.items) |room| {
        if (std.mem.eql(u8, room.id, id)) break room;
    } else return not_found;
    const action = path[slash + 1 ..];
    if (std.mem.startsWith(u8, action, "state/m.room.encryption") and std.mem.eql(u8, method, "GET") and room.encrypted) {
        return .{ .status = "200 OK", .body = "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}" };
    }
    if (std.mem.eql(u8, action, "upgrade")) return self.upgrade(room, user, body);
    if (std.mem.startsWith(u8, action, "state/")) {
        var parts = std.mem.splitScalar(u8, action["state/".len..], '/');
        const kind = std.Uri.percentDecodeInPlace(try a.dupe(u8, parts.next().?));
        const state_key = std.Uri.percentDecodeInPlace(try a.dupe(u8, parts.rest()));
        if (std.mem.eql(u8, method, "PUT")) {
            const before = self.stateContent(room.id, kind, state_key);
            const event_id = try self.addState(room.id, kind, state_key, user, body);
            if (self.state_in_timeline) {
                var event = self.state.items[self.state.items.len - 1].value;
                event.object = try event.object.clone(a);
                if (before) |content| try event.object.put(a, "unsigned", try toValue(a, .{ .prev_content = content }));
                try self.events.append(a, .{ .room = room.id, .transaction_id = event_id, .value = event });
            }
            return reply(a, .{ .event_id = event_id });
        }
        if (self.stateContent(room.id, kind, state_key)) |content| return reply(a, content);
        return not_found;
    }
    if (std.mem.eql(u8, action, "invite")) {
        _ = try self.addState(room.id, "m.room.member", body.object.get("user_id").?.string, user, try toValue(a, .{ .membership = "invite" }));
        return empty;
    }
    for ([_]struct { Text, Text }{ .{ "kick", "leave" }, .{ "ban", "ban" }, .{ "unban", "leave" } }) |moderation| {
        if (!std.mem.eql(u8, action, moderation[0])) continue;
        const target = body.object.get("user_id").?.string;
        _ = try self.addState(room.id, "m.room.member", target, user, try toValue(a, .{ .membership = moderation[1] }));
        return empty;
    }
    if (std.mem.eql(u8, action, "joined_members")) {
        var joined: ObjectMap = .empty;
        for (room.members) |member| try joined.put(a, member, .{ .object = .empty });
        return reply(a, .{ .joined = Value{ .object = joined } });
    }
    const messages = "messages?dir=b&from=before";
    if (std.mem.startsWith(u8, action, messages)) {
        var older: std.ArrayList(Value) = .empty;
        for (self.events.items) |event| if (std.mem.eql(u8, event.room, id)) try older.append(a, event.value);
        const end = try std.fmt.parseInt(usize, std.mem.sliceTo(action[messages.len..], '&'), 10);
        const first = end -| 2;
        const page = older.items[first..end];
        std.mem.reverse(Value, page);
        const start_token = try std.fmt.allocPrint(a, "before{d}", .{end});
        if (first == 0) return reply(a, .{ .start = start_token, .chunk = page });
        return reply(a, .{ .start = start_token, .end = try std.fmt.allocPrint(a, "before{d}", .{first}), .chunk = page });
    }
    if (std.mem.startsWith(u8, action, "redact/")) {
        var parts = std.mem.splitScalar(u8, action["redact/".len..], '/');
        const redacts = std.Uri.percentDecodeInPlace(try a.dupe(u8, parts.next().?));
        const transaction_id = try std.mem.concat(a, u8, &.{ device, "/", parts.next().? });
        for (self.events.items) |event| {
            if (std.mem.eql(u8, event.transaction_id, transaction_id)) return reply(a, .{ .event_id = event.value.object.get("event_id").? });
        }
        // Nobody gets the content any more, not even whoever has not seen the event yet.
        for (self.events.items) |*event| {
            if (!std.mem.eql(u8, event.value.object.get("event_id").?.string, redacts)) continue;
            event.value.object = try event.value.object.clone(a);
            try event.value.object.put(a, "content", .{ .object = .empty });
            try event.value.object.put(a, "unsigned", try toValue(a, .{ .redacted_because = .{ .type = "m.room.redaction", .sender = user } }));
        }
        const event_id = try std.fmt.allocPrint(a, "$event{d}", .{self.events.items.len});
        try self.events.append(a, .{ .room = room.id, .transaction_id = transaction_id, .value = try toValue(a, .{
            .type = "m.room.redaction",
            .sender = user,
            .event_id = event_id,
            .origin_server_ts = 1,
            .redacts = redacts,
            .content = .{ .redacts = redacts },
        }) });
        return reply(a, .{ .event_id = event_id });
    }
    if (std.mem.cutPrefix(u8, action, "report/")) |event| {
        const event_id = std.Uri.percentDecodeInPlace(try a.dupe(u8, event));
        for (self.events.items) |known| if (std.mem.eql(u8, known.value.object.get("event_id").?.string, event_id)) return empty;
        return not_found;
    }
    for ([_]Text{ "typing/", "read_markers", "receipt/" }) |quiet| {
        if (std.mem.startsWith(u8, action, quiet)) return empty;
    }
    if (!std.mem.startsWith(u8, action, "send/")) return error.UnexpectedTarget;
    var parts = std.mem.splitScalar(u8, action["send/".len..], '/');
    const kind = parts.next().?;
    const transaction_id = try std.mem.concat(a, u8, &.{ device, "/", parts.next().? });
    for (self.events.items) |event| {
        if (std.mem.eql(u8, event.transaction_id, transaction_id)) return reply(a, .{ .event_id = event.value.object.get("event_id").? });
    }
    const event_id = try std.fmt.allocPrint(a, "$event{d}", .{self.events.items.len});
    try self.events.append(a, .{ .room = room.id, .transaction_id = transaction_id, .value = try toValue(a, .{
        .type = kind,
        .sender = user,
        .event_id = event_id,
        .origin_server_ts = std.Io.Clock.real.now(self.server.io).toMilliseconds(),
        .content = body,
    }) });
    return reply(a, .{ .event_id = event_id });
}

/// Only the user is in the new room, as the others have to join it.
fn upgrade(self: *TestHomeserver, old: Room, user: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    const id = try std.fmt.allocPrint(a, "!upgraded{d}:matrix.test", .{self.rooms.items.len});
    try self.rooms.append(a, .{ .id = id, .encrypted = old.encrypted, .members = try a.dupe(Text, &.{user}) });
    _ = try self.addState(id, "m.room.create", "", user, try toValue(a, .{ .room_version = body.object.get("new_version").?, .predecessor = .{ .room_id = old.id } }));
    _ = try self.addState(id, "m.room.member", user, user, try toValue(a, .{ .membership = "join" }));
    for ([_]Text{ "m.room.power_levels", "m.room.name" }) |kind| {
        if (self.stateContent(old.id, kind, "")) |content| _ = try self.addState(id, kind, "", user, content);
    }
    _ = try self.addState(old.id, "m.room.tombstone", "", user, try toValue(a, .{ .body = "This room has been replaced", .replacement_room = id }));
    return reply(a, .{ .replacement_room = id });
}

fn createRoom(self: *TestHomeserver, user: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    const id = try std.fmt.allocPrint(a, "!created{d}:matrix.test", .{self.rooms.items.len});
    var encrypted = false;
    if (body.object.get("creation_content")) |content| if (content == .object) {
        _ = try self.addState(id, "m.room.create", "", user, content);
    };
    if (body.object.get("initial_state")) |initial| for (initial.array.items) |event| {
        const kind = event.object.get("type").?.string;
        if (std.mem.eql(u8, kind, "m.room.encryption")) encrypted = true;
        const state_key = if (event.object.get("state_key")) |key| key.string else "";
        _ = try self.addState(id, kind, state_key, user, event.object.get("content").?);
    };
    if (body.object.get("name")) |name| if (name == .string) {
        _ = try self.addState(id, "m.room.name", "", user, try toValue(a, .{ .name = name.string }));
    };
    try self.rooms.append(a, .{ .id = id, .encrypted = encrypted, .members = try a.dupe(Text, &.{user}) });
    _ = try self.addState(id, "m.room.member", user, user, try toValue(a, .{ .membership = "join" }));
    if (body.object.get("invite")) |invited| for (invited.array.items) |other| {
        _ = try self.addState(id, "m.room.member", other.string, user, try toValue(a, .{ .membership = "invite" }));
    };
    return reply(a, .{ .room_id = id });
}

/// The position of a sync is `<events>_<to-device messages>_<key changes>_<state events>_<receipts>_<presence>`.
fn sync(self: *TestHomeserver, user: Text, device: Text, path: Text) !TestServer.Reply {
    const a = self.arena.allocator();
    var since: [6]usize = @splat(0);
    var is_first = true;
    if (std.mem.find(u8, path, "since=")) |index| {
        is_first = false;
        var parts = std.mem.splitScalar(u8, std.mem.sliceTo(path[index + "since=".len ..], '&'), '_');
        for (&since) |*number| number.* = try std.fmt.parseInt(usize, parts.next().?, 10);
    }
    // The user is online while they sync, unless the client says otherwise.
    if (self.statuses.get(user)) |status| {
        const said = try formValue(a, path[(std.mem.findScalar(u8, path, '?') orelse path.len - 1) + 1 ..], "set_presence");
        const now: Text = if (said.len > 0) said else "online";
        if (!std.mem.eql(u8, now, "offline") and !std.mem.eql(u8, now, status.object.get("presence").?.string)) {
            var changed: Value = .{ .object = try status.object.clone(a) };
            try changed.object.put(a, "presence", .{ .string = now });
            try self.setStatus(user, changed);
        }
    }
    var join: ObjectMap = .empty;
    for (self.rooms.items) |room| {
        const is_member = for (room.members) |member| {
            if (std.mem.eql(u8, member, user)) break true;
        } else false;
        if (!is_member or self.left != null and std.mem.eql(u8, self.left.?, room.id)) continue;
        var state: std.ArrayList(Value) = .empty;
        if (is_first) {
            for (room.members, 0..) |member, index| try state.append(a, try toValue(a, .{
                .type = "m.room.member",
                .state_key = member,
                .sender = member,
                .event_id = try std.fmt.allocPrint(a, "$member{d}", .{index}),
                .origin_server_ts = 1,
                .content = .{ .membership = "join" },
            }));
            if (room.encrypted) try state.append(a, try toValue(a, .{
                .type = "m.room.encryption",
                .state_key = "",
                .sender = room.members[0],
                .event_id = "$encryption",
                .origin_server_ts = 1,
                .content = .{ .algorithm = "m.megolm.v1.aes-sha2" },
            }));
        }
        for (self.state.items[since[3]..]) |event| if (std.mem.eql(u8, event.room, room.id)) try state.append(a, event.value);
        var timeline: std.ArrayList(Value) = .empty;
        for (self.events.items[since[0]..]) |event| if (std.mem.eql(u8, event.room, room.id)) {
            var value = event.value;
            if (std.mem.startsWith(u8, event.transaction_id, device) and event.transaction_id[device.len] == '/') {
                value.object = try value.object.clone(a);
                var unsigned: ObjectMap = if (value.object.get("unsigned")) |known| try known.object.clone(a) else .empty;
                try unsigned.put(a, "transaction_id", .{ .string = event.transaction_id[device.len + 1 ..] });
                try value.object.put(a, "unsigned", .{ .object = unsigned });
            }
            try timeline.append(a, value);
        };
        const prefix = try std.fmt.allocPrint(a, "user/{f}/rooms/{f}/tags/", .{ std.fmt.alt(std.Uri.Component{ .raw = user }, .formatEscaped), std.fmt.alt(std.Uri.Component{ .raw = room.id }, .formatEscaped) });
        var tags: std.ArrayList(Value) = .empty;
        var tagged: ObjectMap = .empty;
        var was_tagged = false;
        for (self.account_data.keys(), self.account_data.values()) |key, content| {
            if (!std.mem.startsWith(u8, key, prefix)) continue;
            was_tagged = true;
            if (content != .null) try tagged.put(a, std.Uri.percentDecodeInPlace(try a.dupe(u8, key[prefix.len..])), content);
        }
        // In every sync, like `m.direct`.
        if (was_tagged) try tags.append(a, try toValue(a, .{ .type = "m.tag", .content = .{ .tags = Value{ .object = tagged } } }));
        const data_prefix = try std.fmt.allocPrint(a, "user/{f}/rooms/{f}/account_data/", .{ std.fmt.alt(std.Uri.Component{ .raw = user }, .formatEscaped), std.fmt.alt(std.Uri.Component{ .raw = room.id }, .formatEscaped) });
        for (self.account_data.keys(), self.account_data.values()) |key, content| {
            if (std.mem.cutPrefix(u8, key, data_prefix)) |kind| try tags.append(a, try toValue(a, .{ .type = kind, .content = content }));
        }
        var ephemeral: std.ArrayList(Value) = .empty;
        for (self.receipts.items[since[4]..]) |receipt| if (std.mem.eql(u8, receipt.room, room.id)) try ephemeral.append(a, try toValue(a, .{ .type = "m.receipt", .content = receipt.content }));
        const unread = if (self.unread) |unread| (if (std.mem.eql(u8, unread.room, room.id)) unread.count else 0) else 0;
        if (state.items.len == 0 and timeline.items.len == 0 and tags.items.len == 0 and ephemeral.items.len == 0 and unread == 0) continue;
        const left_out = if (is_first) timeline.items.len -| (self.first_sync_limit orelse timeline.items.len) else 0;
        try join.put(a, room.id, try toValue(a, .{ .state = .{ .events = state.items }, .timeline = .{
            .events = timeline.items[left_out..],
            .limited = left_out > 0,
            .prev_batch = try std.fmt.allocPrint(a, "before{d}", .{left_out}),
        }, .account_data = .{ .events = tags.items }, .ephemeral = .{ .events = ephemeral.items }, .unread_notifications = .{ .notification_count = unread, .highlight_count = 0 } }));
    }
    var messages: std.ArrayList(Value) = .empty;
    for (self.to_device.items[since[1]..]) |message| {
        if (std.mem.eql(u8, message.device, device)) try messages.append(a, message.event);
    }
    const changed: []const Text = if (self.key_changes > since[2]) blk: {
        var changed: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (self.users.values()) |name| try changed.put(a, name, {});
        break :blk changed.keys();
    } else &.{};
    const key_count = if (self.find(device)) |entry| entry.one_time_keys.count() else 0;
    var account: std.ArrayList(Value) = .empty;
    if (is_first) if (self.push_rules) |rules| try account.append(a, try toValue(a, .{ .type = "m.push_rules", .content = try parse(a, rules) }));
    // In every sync, as the position does not count account data.
    for ([_]Text{ "m.direct", "m.ignored_user_list", "io.element.recent_emoji", "im.vector.web.settings", "im.ponies.user_emotes", "im.ponies.emote_rooms", "m.image_pack.rooms" }) |kind| {
        const key = try std.fmt.allocPrint(a, "user/{f}/account_data/{s}", .{ std.fmt.alt(std.Uri.Component{ .raw = user }, .formatEscaped), kind });
        if (self.account_data.get(key)) |content| try account.append(a, try toValue(a, .{ .type = kind, .content = content }));
    }
    var invite: ObjectMap = .empty;
    for (self.invites.items) |entry| if (std.mem.eql(u8, entry.user, user)) {
        var events = (try parse(a, entry.state)).array;
        try events.append(try toValue(a, .{ .type = "m.room.member", .state_key = user, .sender = entry.sender, .content = .{ .membership = "invite", .is_direct = entry.is_direct } }));
        try invite.put(a, entry.room, try toValue(a, .{ .invite_state = .{ .events = Value{ .array = events } } }));
    };
    var leave: ObjectMap = .empty;
    if (self.left) |id| try leave.put(a, id, .{ .object = .empty });
    return reply(a, .{
        .next_batch = try std.fmt.allocPrint(a, "{d}_{d}_{d}_{d}_{d}_{d}", .{ self.events.items.len, self.to_device.items.len, self.key_changes, self.state.items.len, self.receipts.items.len, self.presence_events.items.len }),
        .presence = .{ .events = self.presence_events.items[since[5]..] },
        .account_data = .{ .events = account.items },
        .rooms = .{ .join = Value{ .object = join }, .invite = Value{ .object = invite }, .leave = Value{ .object = leave } },
        .to_device = .{ .events = messages.items },
        .device_lists = .{ .changed = changed },
        .device_one_time_keys_count = .{ .signed_curve25519 = key_count },
    });
}

fn find(self: *TestHomeserver, device: Text) ?*Device {
    for (self.devices.items) |*entry| if (std.mem.eql(u8, entry.device, device)) return entry;
    return null;
}

fn uploadKeys(self: *TestHomeserver, user: Text, device: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    if (body.object.get("device_keys")) |keys| {
        self.key_changes += 1;
        if (self.find(device)) |entry| entry.keys = keys else try self.devices.append(a, .{ .user = user, .device = device, .keys = keys });
    }
    const entry = self.find(device) orelse return error.UnknownDevice;
    if (body.object.get("one_time_keys")) |keys| {
        for (keys.object.keys(), keys.object.values()) |id, key| try entry.one_time_keys.put(a, id, key);
    }
    return reply(a, .{ .one_time_key_counts = .{ .signed_curve25519 = entry.one_time_keys.count() } });
}

fn queryKeys(self: *TestHomeserver, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    var out: ObjectMap = .empty;
    var device_keys: ObjectMap = .empty;
    for (body.object.get("device_keys").?.object.keys()) |user| {
        var devices: ObjectMap = .empty;
        for (self.devices.items) |entry| {
            if (std.mem.eql(u8, entry.user, user)) try devices.put(a, entry.device, entry.keys);
        }
        try device_keys.put(a, user, .{ .object = devices });
        const identity = self.identities.get(user) orelse continue;
        for ([_]Text{ "master_key", "self_signing_key", "user_signing_key" }) |name| {
            const all = try out.getOrPutValue(a, try std.mem.concat(a, u8, &.{ name, "s" }), .{ .object = .empty });
            try all.value_ptr.object.put(a, user, identity.get(name).?);
        }
    }
    try out.put(a, "device_keys", .{ .object = device_keys });
    return reply(a, Value{ .object = out });
}

fn claimKeys(self: *TestHomeserver, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    var out: ObjectMap = .empty;
    const wanted = body.object.get("one_time_keys").?.object;
    for (wanted.keys(), wanted.values()) |user, devices| {
        var claimed: ObjectMap = .empty;
        for (devices.object.keys()) |device| {
            const entry = self.find(device) orelse continue;
            const key = entry.one_time_keys.pop() orelse continue;
            var keys: ObjectMap = .empty;
            try keys.put(a, key.key, key.value);
            try claimed.put(a, device, .{ .object = keys });
        }
        try out.put(a, user, .{ .object = claimed });
    }
    return reply(a, .{ .one_time_keys = Value{ .object = out } });
}

fn sendToDevice(self: *TestHomeserver, sender: Text, path: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    var parts = std.mem.splitScalar(u8, path, '/');
    _ = parts.next();
    const kind = parts.next().?;
    for (body.object.get("messages").?.object.keys(), body.object.get("messages").?.object.values()) |user, devices| {
        for (devices.object.keys(), devices.object.values()) |device, content| {
            const event = try toValue(a, .{ .type = kind, .sender = sender, .content = content });
            for (self.users.keys(), self.users.values()) |known, owner| {
                if (!std.mem.eql(u8, owner, user)) continue;
                if (std.mem.eql(u8, device, "*") or std.mem.eql(u8, device, known)) try self.to_device.append(a, .{ .device = known, .event = event });
            }
        }
    }
    return empty;
}

fn uploadIdentity(self: *TestHomeserver, user: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    if (self.identities.get(user)) |identity| {
        const old = identity.get("master_key").?.object.get("keys").?.object.keys()[0];
        if (std.mem.eql(u8, old, body.object.get("master_key").?.object.get("keys").?.object.keys()[0])) return empty;
        const challenge = "\"flows\":[{\"stages\":[\"m.login.password\"]}],\"params\":{},\"session\":\"uia\"}";
        const auth = body.object.get("auth") orelse return .{ .status = "401 Unauthorized", .body = "{" ++ challenge };
        if (!std.mem.eql(u8, auth.object.get("password").?.string, self.password)) {
            return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"," ++ challenge };
        }
    }
    var identity = body.object;
    _ = identity.orderedRemove("auth");
    try self.identities.put(a, user, identity);
    self.key_changes += 1;
    return empty;
}

fn uploadSignatures(self: *TestHomeserver, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    self.key_changes += 1;
    for (body.object.keys(), body.object.values()) |user, objects| {
        for (objects.object.keys(), objects.object.values()) |id, signed| {
            const target: *Value = if (self.find(id)) |entry| &entry.keys else self.identities.getPtr(user).?.getPtr("master_key").?;
            const all = try target.object.getOrPutValue(a, "signatures", .{ .object = .empty });
            const signers = signed.object.get("signatures").?.object;
            for (signers.keys(), signers.values()) |signer, signatures| {
                const merged = try all.value_ptr.object.getOrPutValue(a, signer, .{ .object = .empty });
                for (signatures.object.keys(), signatures.object.values()) |key, signature| try merged.value_ptr.object.put(a, key, signature);
            }
        }
    }
    return .{ .status = "200 OK", .body = "{\"failures\":{}}" };
}

fn roomKeys(self: *TestHomeserver, method: Text, path: Text, body: Value) !TestServer.Reply {
    const a = self.arena.allocator();
    const is_get = std.mem.eql(u8, method, "GET");
    if (std.mem.eql(u8, path, "version") and !is_get) {
        try self.backups.append(a, .{ .info = body.object });
        return reply(a, .{ .version = try std.fmt.allocPrint(a, "{d}", .{self.backups.items.len}) });
    }
    if (self.backups.items.len == 0) return not_found;
    const version = try std.fmt.allocPrint(a, "{d}", .{self.backups.items.len});
    const current = &self.backups.items[self.backups.items.len - 1];
    var keys: usize = 0;
    for (current.rooms.values()) |room| keys += room.object.get("sessions").?.object.count();
    if (std.mem.startsWith(u8, path, "version")) return reply(a, .{
        .version = version,
        .algorithm = current.info.get("algorithm").?,
        .auth_data = current.info.get("auth_data").?,
        .count = keys,
        .etag = version,
    });
    const asked = path[(std.mem.find(u8, path, "?version=") orelse return error.UnexpectedTarget) + "?version=".len ..];
    if (!std.mem.eql(u8, asked, version)) return .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_WRONG_ROOM_KEYS_VERSION\",\"error\":\"synthetic\"}" };
    if (is_get) return reply(a, .{ .rooms = Value{ .object = current.rooms } });
    for (body.object.get("rooms").?.object.keys(), body.object.get("rooms").?.object.values()) |id, room| {
        const stored = try current.rooms.getOrPutValue(a, id, try parse(a, "{\"sessions\":{}}"));
        const sessions = room.object.get("sessions").?.object;
        for (sessions.keys(), sessions.values()) |session, key| try stored.value_ptr.object.getPtr("sessions").?.object.put(a, session, key);
    }
    return reply(a, .{ .count = keys, .etag = version });
}

fn parse(a: std.mem.Allocator, bytes: Text) !Value {
    return std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
}

fn toValue(a: std.mem.Allocator, value: anytype) !Value {
    return parse(a, try std.json.Stringify.valueAlloc(a, value, .{}));
}

fn reply(a: std.mem.Allocator, value: anytype) !TestServer.Reply {
    return .{ .status = "200 OK", .body = try std.json.Stringify.valueAlloc(a, value, .{}) };
}
