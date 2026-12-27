//! What the call rooms use from the SDK 1.5 (`matrix.rtc`, `matrix.openid`, `matrix.delayed_events`) and from
//! the media layer of the 1:1 calls, until both are here. Once they are, `openid`, `rtc`, `delayed_events`,
//! `FrameSlot`, `FrameLease` and `MediaEngine` become aliases of the real ones, and nothing else in
//! `Rtc*.zig` changes. See docs/rtc-rooms-integration.md.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Allocator = std.mem.Allocator;
const HttpClient = matrix.HttpClient;
const Session = matrix.auth.Session;
const rooms = matrix.rooms;
const Value = std.json.Value;
const Text = []const u8;

/// What a list of rooms tells about the call in one of them.
pub const RtcSummary = struct {
    /// Users, not devices. Null while nobody told, which is not the same as an empty room.
    participant_count: ?u32 = null,
    device_count: u32 = 0,
    joined_locally: bool = false,
    has_screen_share: bool = false,
};

/// Zeroes what it frees, so the copies that a JSON parser makes of a token do not outlive it.
pub const Wiping = struct {
    child: Allocator,

    pub fn allocator(self: *Wiping) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret);
    }

    // Shrinking would leave the tail behind, so callers have to copy and free.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        return len >= memory.len and self.child.rawResize(memory, alignment, len, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        self.child.rawFree(memory, alignment, ret);
    }
};

pub fn freeSecret(allocator: Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

/// What the SDK knows too but does not export.
pub const names = struct {
    pub const legacy_member_type = "org.matrix.msc3401.call.member";
    pub const member_type = "m.rtc.member";
    pub const slot_type = "m.rtc.slot";
    pub const application = "m.call";
    /// The one call of a room.
    pub const room_slot = application ++ "#ROOM";
    /// How long a legacy membership lasts that does not say so.
    pub const default_legacy_expires_ms = 4 * std.time.ms_per_hour;
};

// SDK

pub const Error = rooms.Error;

/// One authenticated request to the homeserver of `session`, without redirects or retries.
fn send(http: *HttpClient, allocator: Allocator, response_allocator: Allocator, session: *const Session, method: enum { get, post, put }, path: Text, body: Text, options: rooms.Options) Error!union(enum) { ok: HttpClient.Response, failed: rooms.Failure } {
    const url = try std.mem.concat(allocator, u8, &.{ session.base_url, path });
    defer allocator.free(url);
    const bearer = try std.mem.concat(allocator, u8, &.{ "Bearer ", session.access_token });
    defer freeSecret(allocator, bearer);
    const headers: []const HttpClient.Header = &.{.{ .name = "authorization", .value = bearer }};
    const policy: HttpClient.CredentialPolicy = switch (session.scheme_policy) {
        .https_only => .https_only,
        .allow_loopback_http => .allow_loopback_http,
    };
    const post: HttpClient.PostOptions = .{ .content_type = HttpClient.json_content_type, .max_body_bytes = options.max_body_bytes, .timeout = options.timeout, .headers = headers, .credential_policy = policy };
    var response = (switch (method) {
        .get => http.get(response_allocator, url, .{ .max_body_bytes = options.max_body_bytes, .timeout = options.timeout, .headers = headers, .credential_policy = policy }),
        .post => http.post(response_allocator, url, body, post),
        .put => http.put(response_allocator, url, body, post),
    }) catch |err| return switch (err) {
        error.OutOfMemory, error.Canceled, error.ConcurrencyUnavailable => |e| e,
        error.ResponseTooLarge => .{ .failed = .response_too_large },
        else => .{ .failed = .{ .transport = matrix.errors.map(err) } },
    };
    if (response.status == 200) return .{ .ok = response };
    defer response.deinit(response_allocator);
    return .{ .failed = try matrix.errors.statusFailure(rooms.Failure, allocator, response) };
}

fn escaped(raw: Text) std.fmt.Alt(std.Uri.Component, std.Uri.Component.formatEscaped) {
    return std.fmt.alt(std.Uri.Component{ .raw = raw }, .formatEscaped);
}

fn string(value: Value, name: Text) ?Text {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string and field.string.len > 0) field.string else null;
}

fn number(value: Value, name: Text) ?u64 {
    if (value != .object) return null;
    return switch (value.object.get(name) orelse return null) {
        .integer => |n| std.math.cast(u64, n),
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

pub const openid = struct {
    pub const Token = struct {
        access_token: []u8,
        token_type: []u8,
        matrix_server_name: []u8,
        expires_in: u64,

        pub fn deinit(self: *Token, allocator: Allocator) void {
            freeSecret(allocator, self.access_token);
            allocator.free(self.token_type);
            allocator.free(self.matrix_server_name);
            self.* = undefined;
        }

        pub fn format(self: Token, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("Token{{ expires_in={d}, [REDACTED] }}", .{self.expires_in});
        }
    };

    pub const Outcome = union(enum) {
        token: Token,
        failed: rooms.Failure,

        pub fn deinit(self: *Outcome, allocator: Allocator) void {
            switch (self.*) {
                inline .token => |*token| token.deinit(allocator),
                .failed => |*failure| failure.deinit(),
            }
            self.* = undefined;
        }
    };

    pub fn requestToken(http: *HttpClient, allocator: Allocator, session: *const Session, options: rooms.Options) Error!Outcome {
        var wiping: Wiping = .{ .child = allocator };
        const temporary = wiping.allocator();
        const path = try std.fmt.allocPrint(allocator, "/_matrix/client/v3/user/{f}/openid/request_token", .{escaped(session.user_id)});
        defer allocator.free(path);
        var response = switch (try send(http, allocator, temporary, session, .post, path, "{}", options)) {
            .ok => |ok| ok,
            .failed => |failure| return .{ .failed = failure },
        };
        defer response.deinit(temporary);
        const doc = matrix.parseJson(temporary, response.body) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid_response };
        defer doc.deinit();
        const invalid: Outcome = .{ .failed = .invalid_response };
        const secret = string(doc.value, "access_token") orelse return invalid;
        const kind = string(doc.value, "token_type") orelse return invalid;
        const server = string(doc.value, "matrix_server_name") orelse return invalid;
        const expires = number(doc.value, "expires_in") orelse return invalid;
        const access_token = try allocator.dupe(u8, secret);
        errdefer freeSecret(allocator, access_token);
        const token_type = try allocator.dupe(u8, kind);
        errdefer allocator.free(token_type);
        return .{ .token = .{ .access_token = access_token, .token_type = token_type, .matrix_server_name = try allocator.dupe(u8, server), .expires_in = expires } };
    }
};

pub const rtc = struct {
    pub const room_type = "org.matrix.msc3401.call";
    pub const creation_content = "{\"type\":\"" ++ room_type ++ "\"}";
    const max_members = 512;
    const max_transports = 16;

    pub const MembershipMode = enum { legacy_state, sticky };
    pub const TransportMode = enum { stable, msc4143 };
    pub const FocusSelection = enum { oldest_membership, multi_sfu };

    pub const LiveKit = struct {
        /// Of the SFU. With it, the homeserver gives out the tokens.
        url: ?Text = null,
        /// Of the older service that takes an OpenID token.
        service_url: ?Text = null,
        server_name: ?Text = null,
        alias: ?Text = null,

        pub fn isValid(self: LiveKit) bool {
            if (self.url == null and self.service_url == null or self.url == null and self.server_name != null) return false;
            if (self.url) |url| if (!isUrl(url, "wss")) return false;
            if (self.service_url) |url| if (!isUrl(url, "https")) return false;
            return true;
        }
    };

    fn isUrl(url: Text, comptime scheme: Text) bool {
        if (url.len > matrix.discovery.max_base_url_bytes or !std.ascii.startsWithIgnoreCase(url, scheme ++ "://")) return false;
        var buffer: [3 * matrix.discovery.max_base_url_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const https = std.mem.concat(fixed.allocator(), u8, &.{ "https", url[scheme.len..] }) catch return false;
        _ = matrix.discovery.validateBaseUrl(fixed.allocator(), https, .https_only) catch return false;
        return true;
    }

    pub const Transport = union(enum) { livekit: LiveKit, unknown: Value };

    /// Owns the tree that the transports borrow.
    pub const TransportList = struct {
        arena: std.heap.ArenaAllocator,
        items: []const Transport,

        pub fn deinit(self: *TransportList) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };

    pub const TransportsOutcome = union(enum) {
        transports: TransportList,
        failed: rooms.Failure,

        pub fn deinit(self: *TransportsOutcome, _: Allocator) void {
            switch (self.*) {
                .transports => |*list| list.deinit(),
                .failed => |*failure| failure.deinit(),
            }
            self.* = undefined;
        }
    };

    pub const ParseError = error{ InvalidRtc, UnsupportedEncryption, OutOfMemory };
    pub const EncodeError = error{ InvalidRtc, OutOfMemory };

    fn transportOf(value: Value) ?Transport {
        const kind = string(value, "type") orelse return null;
        if (!std.mem.eql(u8, kind, "m.livekit") and !std.mem.eql(u8, kind, "livekit")) return .{ .unknown = value };
        const found: LiveKit = .{
            .url = string(value, "url"),
            .service_url = string(value, "livekit_service_url"),
            .server_name = string(value, "server_name"),
            .alias = string(value, "livekit_alias"),
        };
        return if (found.isValid()) .{ .livekit = found } else null;
    }

    fn transportsOf(a: Allocator, list: Value) Allocator.Error![]const Transport {
        if (list != .array) return &.{};
        var found: std.ArrayList(Transport) = .empty;
        // One that is malformed says nothing about the others.
        for (list.array.items) |item| if (found.items.len < max_transports) if (transportOf(item)) |transport| try found.append(a, transport);
        return found.items;
    }

    fn parseList(allocator: Allocator, body: Text, keys: []const Text) ParseError!TransportList {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        // The strings of the tree may point into the text.
        const doc = matrix.parseJson(a, try a.dupe(u8, body)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRtc;
        if (doc.value != .object) return error.InvalidRtc;
        for (keys) |name| if (doc.value.object.get(name)) |list| {
            const items = try transportsOf(a, list);
            return .{ .arena = arena, .items = items };
        };
        return .{ .arena = arena, .items = &.{} };
    }

    pub fn parseWellKnownFoci(allocator: Allocator, body: Text) ParseError!TransportList {
        return parseList(allocator, body, &.{ "org.matrix.msc4143.rtc_foci", "m.rtc_foci" });
    }

    pub fn getTransports(http: *HttpClient, allocator: Allocator, session: *const Session, mode: TransportMode, options: rooms.Options) Error!TransportsOutcome {
        const path, const name = switch (mode) {
            .stable => .{ "/_matrix/client/v1/rtc/transports", "transports" },
            .msc4143 => .{ "/_matrix/client/unstable/org.matrix.msc4143/rtc/transports", "rtc_transports" },
        };
        var response = switch (try send(http, allocator, allocator, session, .get, path, "", options)) {
            .ok => |ok| ok,
            .failed => |failure| return .{ .failed = failure },
        };
        defer response.deinit(allocator);
        return .{ .transports = parseList(allocator, response.body, &.{name}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid_response } };
    }

    pub const LiveKitTokenRequest = struct {
        mode: TransportMode = .stable,
        url: Text,
        room_id: Text,
        slot_id: Text,
        member_id: Text,
        server_name: ?Text = null,
    };

    pub const LiveKitToken = struct {
        jwt: []u8,

        pub fn deinit(self: *LiveKitToken, allocator: Allocator) void {
            freeSecret(allocator, self.jwt);
            self.* = undefined;
        }

        pub fn format(_: LiveKitToken, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll("LiveKitToken{ [REDACTED] }");
        }
    };

    pub const LiveKitTokenOutcome = union(enum) {
        token: LiveKitToken,
        failed: rooms.Failure,

        pub fn deinit(self: *LiveKitTokenOutcome, allocator: Allocator) void {
            switch (self.*) {
                .token => |*token| token.deinit(allocator),
                .failed => |*failure| failure.deinit(),
            }
            self.* = undefined;
        }
    };

    pub fn requestLiveKitToken(http: *HttpClient, allocator: Allocator, session: *const Session, request: LiveKitTokenRequest, options: rooms.Options) Error!LiveKitTokenOutcome {
        var wiping: Wiping = .{ .child = allocator };
        const temporary = wiping.allocator();
        const body = try std.json.Stringify.valueAlloc(allocator, .{ .url = request.url, .room_id = request.room_id, .slot_id = request.slot_id, .member_id = request.member_id, .server_name = request.server_name }, .{ .emit_null_optional_fields = false });
        defer allocator.free(body);
        var response = switch (try send(http, allocator, temporary, session, .post, switch (request.mode) {
            .stable => "/_matrix/client/v1/rtc/livekit/get_token",
            .msc4143 => "/_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token",
        }, body, options)) {
            .ok => |ok| ok,
            .failed => |failure| return .{ .failed = failure },
        };
        defer response.deinit(temporary);
        const doc = matrix.parseJson(temporary, response.body) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid_response };
        defer doc.deinit();
        return .{ .token = .{ .jwt = try allocator.dupe(u8, string(doc.value, "jwt") orelse return .{ .failed = .invalid_response }) } };
    }

    pub const Membership = struct {
        mode: MembershipMode,
        sender: Text,
        device_id: ?Text,
        member_id: Text,
        slot_id: Text,
        created_ts: u64,
        /// After `created_ts`. Null for `sticky`, which ends with the stickiness of its event.
        expires_ms: ?u64,
        transports: []const Transport,
    };

    /// Owns its arrays and borrows the texts of the event.
    pub const MembershipList = struct {
        arena: std.heap.ArenaAllocator,
        items: []const Membership,

        pub fn deinit(self: *MembershipList) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };

    /// The underscore is because the server refuses a state key that starts like another user.
    pub fn legacyStateKeyAlloc(allocator: Allocator, user_id: Text, device_id: Text, call_id: Text) EncodeError![]u8 {
        return std.fmt.allocPrint(allocator, "_{s}_{s}_{s}{s}", .{ user_id, device_id, names.application, call_id });
    }

    fn isPerMember(value: Value) bool {
        const kind = string(value, "type") orelse return false;
        return std.mem.eql(u8, kind, "m.per_member") or std.mem.eql(u8, kind, "org.matrix.msc4143.per_member");
    }

    fn isAligned(slot_id: Text, kind: Text) bool {
        return slot_id.len > kind.len and std.mem.startsWith(u8, slot_id, kind) and slot_id[kind.len] == '#';
    }

    /// Null for an event about something else. None for one that ends a membership.
    pub fn parseMembership(allocator: Allocator, event: matrix.Event) ParseError!?MembershipList {
        const is_sticky = std.mem.eql(u8, event.event_type, names.member_type);
        if (!is_sticky and !std.mem.eql(u8, event.event_type, names.legacy_member_type) and !std.mem.eql(u8, event.event_type, "m.call.member")) return null;
        const sender = (event.sender orelse return error.InvalidRtc).bytes;
        const content = event.raw.object.get("content") orelse return error.InvalidRtc;
        const sent = number(event.raw, "origin_server_ts") orelse return error.InvalidRtc;
        if (is_sticky != (event.state_key == null)) return error.InvalidRtc;
        if (content.object.get("encryption")) |value| if (!isPerMember(value)) return error.UnsupportedEncryption;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var found: std.ArrayList(Membership) = .empty;
        if (is_sticky) {
            if (try parseSticky(a, sender, sent, content)) |member| try found.append(a, member);
        } else if (content.object.count() > 0) {
            // Older clients list all of their devices in one event.
            const many = content.object.get("memberships");
            const list: []const Value = if (many) |value| (if (value == .array) value.array.items else return error.InvalidRtc) else (&content)[0..1];
            for (list) |item| {
                if (found.items.len == max_members) break;
                try found.append(a, parseLegacy(a, sender, sent, item) catch |err| if (err == error.InvalidRtc and many != null) continue else return err);
            }
        }
        return .{ .arena = arena, .items = found.items };
    }

    fn parseSticky(a: Allocator, sender: Text, sent: u64, content: Value) ParseError!?Membership {
        const member = content.object.get("member") orelse return error.InvalidRtc;
        const id = string(member, "id") orelse return error.InvalidRtc;
        const slot = string(content, "slot_id") orelse return error.InvalidRtc;
        // The key decides which event replaces which.
        if (!std.mem.eql(u8, string(content, "sticky_key") orelse string(content, "msc4354_sticky_key") orelse "", id)) return error.InvalidRtc;
        const status = string(member, "membership") orelse return error.InvalidRtc;
        if (std.mem.eql(u8, status, "leave")) return null;
        const app = string(content.object.get("application") orelse return error.InvalidRtc, "type") orelse return error.InvalidRtc;
        if (!std.mem.eql(u8, status, "join") or !isAligned(slot, app)) return error.InvalidRtc;
        const transports = content.object.get("transports") orelse Value.null;
        return .{
            .mode = .sticky,
            .sender = sender,
            .device_id = string(member, "device_id"),
            .member_id = id,
            .slot_id = slot,
            .created_ts = sent,
            .expires_ms = null,
            .transports = if (transports == .object) try transportsOf(a, transports.object.get("published") orelse .null) else &.{},
        };
    }

    fn parseLegacy(a: Allocator, sender: Text, sent: u64, item: Value) ParseError!Membership {
        const device = string(item, "device_id") orelse return error.InvalidRtc;
        const app = string(item, "application") orelse return error.InvalidRtc;
        const call = string(item, "call_id") orelse "";
        return .{
            .mode = .legacy_state,
            .sender = sender,
            .device_id = device,
            .member_id = string(item, "membershipID") orelse try std.fmt.allocPrint(a, "{s}:{s}", .{ sender, device }),
            .slot_id = try std.fmt.allocPrint(a, "{s}#{s}", .{ app, if (call.len == 0) "ROOM" else call }),
            .created_ts = number(item, "created_ts") orelse sent,
            .expires_ms = number(item, "expires") orelse names.default_legacy_expires_ms,
            .transports = try transportsOf(a, item.object.get("foci_preferred") orelse .null),
        };
    }

    pub const Slot = struct {
        id: Text,
        /// Null when the slot is closed.
        application: ?Text = null,
        encryption: Encryption = .none,

        pub const Encryption = enum { none, per_member, unknown };

        /// How to encrypt the media of the slot. Do not connect on an error.
        pub fn mechanism(self: Slot, room_is_encrypted: bool) error{ SlotClosed, UnsupportedEncryption }!Encryption {
            if (self.application == null) return error.SlotClosed;
            if (self.encryption == .unknown) return error.UnsupportedEncryption;
            if (room_is_encrypted != (self.encryption == .per_member)) return error.SlotClosed;
            return self.encryption;
        }
    };

    pub fn parseSlot(event: matrix.Event) ParseError!?Slot {
        if (!std.mem.eql(u8, event.event_type, names.slot_type)) return null;
        const closed: Slot = .{ .id = event.state_key orelse return error.InvalidRtc };
        const content = event.raw.object.get("content") orelse return error.InvalidRtc;
        if (!std.mem.eql(u8, string(content, "status") orelse "", "open")) return closed;
        const app = string(content.object.get("application") orelse return closed, "type") orelse return closed;
        if (!isAligned(closed.id, app)) return closed;
        return .{ .id = closed.id, .application = app, .encryption = if (content.object.get("encryption")) |value| if (isPerMember(value)) .per_member else .unknown else .none };
    }

    pub const MembershipContent = union(enum) {
        legacy_join: struct { device_id: Text, call_id: Text = "", member_id: ?Text = null, created_ts: ?u64 = null, expires_ms: u64 = names.default_legacy_expires_ms, focus_selection: FocusSelection = .multi_sfu, transports: []const LiveKit },
        legacy_leave,
        sticky_join: struct { slot_id: Text, member_id: Text, application: Text = names.application, user_id: ?Text = null, device_id: ?Text = null, transports: []const LiveKit, can_subscribe: []const Text = &.{ "m.livekit", "livekit" } },
        sticky_leave: struct { slot_id: Text, member_id: Text, reason: ?Text = null },
    };

    /// `legacy` decides the name of the type, as some clients reject a membership with the new one.
    fn writeTransport(w: *std.json.Stringify, transport: LiveKit, legacy: bool) !void {
        try w.beginObject();
        for ([_]Text{ "type", "url", "livekit_service_url", "server_name", "livekit_alias" }, [_]?Text{ if (legacy) "livekit" else "m.livekit", transport.url, transport.service_url, transport.server_name, transport.alias }) |name, value| if (value) |text| {
            try w.objectField(name);
            try w.write(text);
        };
        try w.endObject();
    }

    const Written = struct {
        transports: []const LiveKit,
        legacy: bool,

        pub fn jsonStringify(self: Written, w: *std.json.Stringify) !void {
            try w.beginArray();
            for (self.transports) |transport| try writeTransport(w, transport, self.legacy or transport.url == null);
            try w.endArray();
        }
    };

    pub fn membershipJsonAlloc(allocator: Allocator, content: MembershipContent) EncodeError![]u8 {
        const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        switch (content) {
            inline .legacy_join, .sticky_join => |join| for (join.transports) |transport| if (!transport.isValid()) return error.InvalidRtc,
            else => {},
        }
        return switch (content) {
            .legacy_leave => allocator.dupe(u8, "{}"),
            .legacy_join => |join| std.json.Stringify.valueAlloc(allocator, .{
                .application = names.application,
                .call_id = join.call_id,
                .scope = "m.room",
                .device_id = join.device_id,
                .membershipID = join.member_id,
                .created_ts = join.created_ts,
                .expires = join.expires_ms,
                .focus_active = .{ .type = "livekit", .focus_selection = join.focus_selection },
                .foci_preferred = Written{ .transports = join.transports, .legacy = true },
            }, options),
            .sticky_join => |join| std.json.Stringify.valueAlloc(allocator, .{
                .slot_id = join.slot_id,
                .member = .{ .id = join.member_id, .membership = "join", .user_id = join.user_id, .device_id = join.device_id },
                .application = .{ .type = join.application },
                .transports = .{ .published = Written{ .transports = join.transports, .legacy = false }, .can_subscribe = join.can_subscribe },
                .sticky_key = join.member_id,
                .msc4354_sticky_key = join.member_id,
            }, options),
            .sticky_leave => |leave| std.json.Stringify.valueAlloc(allocator, .{
                .slot_id = leave.slot_id,
                .member = .{ .id = leave.member_id, .membership = "leave" },
                .leave_reason = @as(?struct { code: Text }, if (leave.reason) |code| .{ .code = code } else null),
                .sticky_key = leave.member_id,
                .msc4354_sticky_key = leave.member_id,
            }, options),
        };
    }

    /// The SFU of whoever is in the call for the longest time, on which legacy clients meet.
    pub fn selectOldestFocus(members: []const Membership) ?LiveKit {
        var oldest: ?Membership = null;
        for (members) |member| {
            for (member.transports) |transport| {
                if (transport != .livekit) continue;
                if (oldest) |other| if (other.created_ts < member.created_ts or other.created_ts == member.created_ts and std.mem.order(u8, other.member_id, member.member_id) != .gt) break;
                oldest = member;
                break;
            }
        }
        for ((oldest orelse return null).transports) |transport| if (transport == .livekit) return transport.livekit;
        return null;
    }
};

pub const delayed_events = struct {
    pub const Mode = enum { stable, msc4140, legacy_query };
    pub const Action = enum { restart, cancel, send };

    pub const Schedule = struct {
        mode: Mode,
        room_id: Text,
        event_type: Text,
        transaction_id: Text,
        content_json: Text,
        state_key: ?Text = null,
        delay_ms: u64,
        sticky_duration_ms: ?u64 = null,
    };

    pub const ScheduleOutcome = union(enum) {
        delay_id: []u8,
        failed: matrix.send.Failure,

        pub fn deinit(self: *ScheduleOutcome, allocator: Allocator) void {
            switch (self.*) {
                .delay_id => |id| allocator.free(id),
                .failed => |*failure| failure.deinit(),
            }
            self.* = undefined;
        }
    };

    const room_path = "/_matrix/client/v3/rooms/{f}/";

    pub fn schedule(http: *HttpClient, allocator: Allocator, session: *const Session, request: Schedule, options: rooms.Options) Error!ScheduleOutcome {
        var response = switch (try put(http, allocator, session, request, options)) {
            .ok => |ok| ok,
            .failed => |failure| switch (failure) {
                inline else => |payload, tag| return .{ .failed = @unionInit(matrix.send.Failure, @tagName(tag), payload) },
            },
        };
        defer response.deinit(allocator);
        const doc = matrix.parseJson(allocator, response.body) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid_response };
        defer doc.deinit();
        return .{ .delay_id = try allocator.dupe(u8, string(doc.value, "delay_id") orelse return .{ .failed = .invalid_response }) };
    }

    fn put(http: *HttpClient, allocator: Allocator, session: *const Session, request: Schedule, options: rooms.Options) @typeInfo(@TypeOf(send)).@"fn".return_type.? {
        const room = escaped(request.room_id);
        const kind = escaped(request.event_type);
        if (request.mode != .legacy_query) {
            const root = if (request.mode == .stable) "/_matrix/client/v3" else "/_matrix/client/unstable/org.matrix.msc4140";
            const path = try std.fmt.allocPrint(allocator, "{s}/rooms/{f}/delayed_event/{f}/{f}", .{ root, room, kind, escaped(request.transaction_id) });
            defer allocator.free(path);
            const content = matrix.parseJson(allocator, request.content_json) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .failed = .invalid_request };
            defer content.deinit();
            const body = try std.json.Stringify.valueAlloc(allocator, .{ .delay_ms = request.delay_ms, .state_key = request.state_key, .sticky_duration_ms = if (request.mode == .stable) request.sticky_duration_ms else null, .@"org.matrix.msc4354.sticky_duration_ms" = if (request.mode == .stable) null else request.sticky_duration_ms, .content = content.value }, .{ .emit_null_optional_fields = false });
            defer allocator.free(body);
            return send(http, allocator, allocator, session, .put, path, body, options);
        }
        var path: std.Io.Writer.Allocating = .init(allocator);
        defer path.deinit();
        const w = &path.writer;
        (if (request.state_key) |key|
            w.print(room_path ++ "state/{f}/{f}", .{ room, kind, escaped(key) })
        else
            w.print(room_path ++ "send/{f}/{f}", .{ room, kind, escaped(request.transaction_id) })) catch return error.OutOfMemory;
        w.print("?org.matrix.msc4140.delay={d}", .{request.delay_ms}) catch return error.OutOfMemory;
        if (request.sticky_duration_ms) |duration| w.print("&org.matrix.msc4354.sticky_duration_ms={d}", .{duration}) catch return error.OutOfMemory;
        return send(http, allocator, allocator, session, .put, path.written(), request.content_json, options);
    }

    pub fn manage(http: *HttpClient, allocator: Allocator, session: *const Session, mode: Mode, delay_id: Text, action: Action, options: rooms.Options) Error!rooms.Outcome {
        const id = escaped(delay_id);
        const path = switch (mode) {
            .stable => try std.fmt.allocPrint(allocator, "/_matrix/client/v1/delayed_events/{f}/{t}", .{ id, action }),
            .msc4140 => try std.fmt.allocPrint(allocator, "/_matrix/client/unstable/org.matrix.msc4140/delayed_events/{f}/{t}", .{ id, action }),
            .legacy_query => try std.fmt.allocPrint(allocator, "/_matrix/client/unstable/org.matrix.msc4140/delayed_events/{f}", .{id}),
        };
        defer allocator.free(path);
        const body = if (mode == .legacy_query) try std.fmt.allocPrint(allocator, "{{\"action\":\"{t}\"}}", .{action}) else try allocator.dupe(u8, "{}");
        defer allocator.free(body);
        switch (try send(http, allocator, allocator, session, .post, path, body, options)) {
            .ok => |ok| {
                var response = ok;
                response.deinit(allocator);
                return .done;
            },
            .failed => |failure| return .{ .failed = failure },
        }
    }
};

pub const sticky = struct {
    /// Only for rooms without encryption. `matrix.send.sendEvent` needs the `SyncClient`, which the worker of
    /// the actions does not have.
    pub fn sendEvent(http: *HttpClient, allocator: Allocator, session: *const Session, mode: delayed_events.Mode, room_id: Text, event_type: Text, transaction_id: Text, content_json: Text, duration_ms: u64) Error!rooms.Outcome {
        const path = try std.fmt.allocPrint(allocator, "/_matrix/client/v3/rooms/{f}/send/{f}/{f}?{s}={d}", .{ escaped(room_id), escaped(event_type), escaped(transaction_id), if (mode == .stable) "sticky_duration_ms" else "org.matrix.msc4354.sticky_duration_ms", duration_ms });
        defer allocator.free(path);
        switch (try send(http, allocator, allocator, session, .put, path, content_json, .{})) {
            .ok => |ok| {
                var response = ok;
                response.deinit(allocator);
                return .done;
            },
            .failed => |failure| return .{ .failed = failure },
        }
    }
};

// Media

/// Of one picture, as in `FrameMailbox`. The state 3 is a picture that somebody looks at, and 0 a free one.
pub const FrameSlot = extern struct {
    state: std.atomic.Value(u32),
    width: u32,
    height: u32,
    stride: u32,
    generation: u64,
    reserved: [40]u8,
};

/// A BGRA picture that stays as it is until `release`.
pub const FrameLease = struct {
    width: u32,
    height: u32,
    stride: u32,
    generation: u64,
    bgra: Text,
    slot: *FrameSlot,

    pub fn release(self: *FrameLease) void {
        _ = self.slot.state.cmpxchgStrong(3, 0, .acq_rel, .monotonic);
        self.* = undefined;
    }
};

pub const MediaEngine = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    /// Never zero and never used again. Zero stands for what belongs to no call, such as the preview.
    pub const SessionId = u64;
    pub const TrackId = u64;
    pub const DeviceKind = enum { microphone, speaker, camera };
    pub const TrackKind = enum { microphone, camera, screen };

    pub const Error = error{ Unavailable, PermissionDenied, DeviceLost, InvalidCommand, QueueFull, OutOfMemory, Closed };

    pub const VTable = struct {
        submit: *const fn (*anyopaque, Command) MediaEngine.Error!void,
        drain: *const fn (*anyopaque, []Event) usize,
        acquire: *const fn (*anyopaque, TrackId) ?FrameLease,
        shutdown: *const fn (*anyopaque, std.Io) void,
    };

    pub const IceServer = struct { uris: []const Text, username: Text = "", credential: Text = "" };
    pub const DescriptionKind = enum { offer, answer, rollback };
    pub const Candidate = struct { session: SessionId, candidate: Text, sdp_mid: ?Text = null, sdp_m_line_index: ?u32 = null };

    pub const Command = union(enum) {
        enumerate,
        select_device: struct { kind: DeviceKind, id: Text },
        preview: struct { enabled: bool },
        open_peer: struct { session: SessionId, ice_servers: []const IceServer = &.{}, relay_only: bool = false, microphone: bool = true, camera: bool = false },
        create_offer: struct { session: SessionId },
        create_answer: struct { session: SessionId },
        remote_description: struct { session: SessionId, kind: DescriptionKind, sdp: Text },
        remote_candidate: Candidate,
        restart_ice: struct { session: SessionId, ice_servers: []const IceServer = &.{} },
        set_enabled: struct { session: SessionId, kind: TrackKind, enabled: bool },
        set_hold: struct { session: SessionId, held: bool },
        start_share: struct { session: SessionId, source: Text = "" },
        stop_share: struct { session: SessionId },
        /// Subscribes to nothing and publishes nothing by itself.
        connect_sfu: struct { session: SessionId, url: Text, token: Text },
        disconnect_sfu: struct { session: SessionId },
        set_subscription: struct { session: SessionId, participant: Text, kind: TrackKind, subscribed: bool },
        install_media_key: struct { session: SessionId, participant: Text, index: u8, key: Text },
        close: struct { session: SessionId },
    };

    pub const Device = struct { kind: DeviceKind, id: Text, name: Text, is_default: bool = false };
    pub const ConnectionState = enum { connecting, connected, disconnected, failed };
    pub const FailureReason = enum { unavailable, media, negotiation, transport };
    pub const EncryptionState = enum { ok, missing_key, failed };
    pub const Speaker = struct { participant: Text, level: u8 };

    /// The texts are valid until the next `drain`.
    pub const Event = union(enum) {
        devices: []const Device,
        device_lost: struct { kind: DeviceKind, id: Text },
        permission_denied: struct { session: SessionId, kind: TrackKind },
        local_description: struct { session: SessionId, kind: DescriptionKind, sdp: Text },
        local_candidate: Candidate,
        connection: struct { session: SessionId, state: ConnectionState },
        negotiation_needed: struct { session: SessionId },
        failed: struct { session: SessionId, reason: FailureReason },
        track_added: struct { session: SessionId, track: TrackId, kind: TrackKind, participant: Text = "", is_local: bool = false, stream: Text = "" },
        track_removed: struct { session: SessionId, track: TrackId },
        frame_ready: struct { session: SessionId, track: TrackId, generation: u64 },
        participant_joined: struct { session: SessionId, participant: Text },
        participant_left: struct { session: SessionId, participant: Text },
        active_speakers: struct { session: SessionId, speakers: []const Speaker },
        encryption_status: struct { session: SessionId, participant: Text, state: EncryptionState },
        closed: struct { session: SessionId },

        pub fn sessionOf(self: Event) ?SessionId {
            return switch (self) {
                .devices, .device_lost => null,
                inline else => |event| event.session,
            };
        }
    };

    pub fn submit(self: MediaEngine, command: Command) MediaEngine.Error!void {
        return self.vtable.submit(self.ctx, command);
    }

    pub fn drain(self: MediaEngine, events: []Event) usize {
        return self.vtable.drain(self.ctx, events);
    }

    pub fn acquire(self: MediaEngine, track: TrackId) ?FrameLease {
        return self.vtable.acquire(self.ctx, track);
    }

    pub fn shutdown(self: MediaEngine, io: std.Io) void {
        self.vtable.shutdown(self.ctx, io);
    }
};

pub const VideoTile = struct {
    /// Draws the picture as large as it fits. False if its numbers do not add up.
    pub fn draw(c: *ui.Context, frame: FrameLease, box: ui.Size) bool {
        const row = std.math.mul(u32, frame.width, 4) catch return false;
        const bytes = std.math.mul(usize, frame.stride, frame.height) catch return false;
        if (frame.width == 0 or frame.height == 0 or frame.stride < row or frame.bgra.len < bytes) return false;
        const w: f32 = @floatFromInt(frame.width);
        const h: f32 = @floatFromInt(frame.height);
        const scale = @min(box.w / w, box.h / h);
        ui.texture(c, .{ .width = .{ .px = @max(1, w * scale) }, .height = .{ .px = @max(1, h * scale) } }, .{ .width = frame.width, .height = frame.height, .stride = frame.stride, .bgra = frame.bgra }, .{ 0, 0, 1, 1 }, 1);
        return true;
    }
};

/// An SFU in memory, for the tests: no sockets, no devices and no clock. It says only what a test queues.
pub const FakeSfuEngine = struct {
    allocator: Allocator,
    commands: std.ArrayList(Seen) = .empty,
    events: std.ArrayList(MediaEngine.Event) = .empty,
    /// Every participant and kind it was asked to send, as `kind:participant`.
    subscribed: std.StringArrayHashMapUnmanaged(void) = .empty,
    enabled: std.EnumSet(MediaEngine.TrackKind) = .empty,
    sharing: bool = false,
    previewing: bool = false,
    connected: ?MediaEngine.SessionId = null,
    url: []u8 = &.{},
    token: []u8 = &.{},
    pixels: [4 * 4 * 4]u8 = @splat(0x80),
    slots: [32]FrameSlot = @splat(std.mem.zeroes(FrameSlot)),
    /// Answers the next command.
    fault: ?MediaEngine.Error = null,

    pub const Seen = std.meta.Tag(MediaEngine.Command);

    pub fn deinit(self: *FakeSfuEngine) void {
        self.drop();
        self.commands.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.subscribed.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn engine(self: *FakeSfuEngine) MediaEngine {
        return .{ .ctx = self, .vtable = &.{ .submit = submit, .drain = drain, .acquire = acquire, .shutdown = shutdown } };
    }

    pub fn count(self: *const FakeSfuEngine, kind: Seen) usize {
        return std.mem.countScalar(Seen, self.commands.items, kind);
    }

    /// The texts have to stay until the event was handled.
    pub fn say(self: *FakeSfuEngine, event: MediaEngine.Event) !void {
        try self.events.append(self.allocator, event);
    }

    pub fn sends(self: *const FakeSfuEngine, participant: Text, kind: MediaEngine.TrackKind) bool {
        var buffer: [512]u8 = undefined;
        return self.subscribed.contains(std.fmt.bufPrint(&buffer, "{t}:{s}", .{ kind, participant }) catch return false);
    }

    /// Pictures that somebody still holds.
    pub fn leases(self: *const FakeSfuEngine) usize {
        var held: usize = 0;
        for (&self.slots) |*slot| held += @intFromBool(slot.state.load(.monotonic) != 0);
        return held;
    }

    fn drop(self: *FakeSfuEngine) void {
        freeSecret(self.allocator, self.token);
        self.allocator.free(self.url);
        self.token = &.{};
        self.url = &.{};
        self.connected = null;
        self.enabled = .empty;
        self.sharing = false;
        for (self.subscribed.keys()) |key| self.allocator.free(key);
        self.subscribed.clearRetainingCapacity();
    }

    fn submit(ctx: *anyopaque, command: MediaEngine.Command) MediaEngine.Error!void {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        if (self.fault) |fault| {
            self.fault = null;
            return fault;
        }
        try self.commands.append(self.allocator, command);
        switch (command) {
            .preview => |preview| self.previewing = preview.enabled,
            .connect_sfu => |connect| {
                self.drop();
                self.url = try self.allocator.dupe(u8, connect.url);
                self.token = try self.allocator.dupe(u8, connect.token);
                self.connected = connect.session;
            },
            .disconnect_sfu, .close => self.drop(),
            .set_enabled => |set| self.enabled.setPresent(set.kind, set.enabled),
            .start_share => self.sharing = true,
            .stop_share => self.sharing = false,
            .set_subscription => |set| {
                const key = try std.fmt.allocPrint(self.allocator, "{t}:{s}", .{ set.kind, set.participant });
                if (self.subscribed.fetchSwapRemove(key)) |old| self.allocator.free(old.key);
                if (set.subscribed) return self.subscribed.put(self.allocator, key, {});
                self.allocator.free(key);
            },
            else => {},
        }
    }

    fn drain(ctx: *anyopaque, events: []MediaEngine.Event) usize {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        const n = @min(events.len, self.events.items.len);
        @memcpy(events[0..n], self.events.items[0..n]);
        self.events.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    /// One picture for each track, until the last one is given back.
    fn acquire(ctx: *anyopaque, track: MediaEngine.TrackId) ?FrameLease {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        const slot = &self.slots[@intCast(track % self.slots.len)];
        if (slot.state.cmpxchgStrong(0, 3, .acq_rel, .monotonic) != null) return null;
        slot.generation += 1;
        return .{ .bgra = &self.pixels, .width = 4, .height = 4, .stride = 16, .generation = slot.generation, .slot = slot };
    }

    fn shutdown(ctx: *anyopaque, _: std.Io) void {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        self.drop();
        self.previewing = false;
    }
};
