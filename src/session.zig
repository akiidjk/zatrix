const std = @import("std");
const i18n = @import("i18n.zig");
const matrix = @import("matrix");
const auth = matrix.auth;
const SecretStore = @import("SecretStore.zig");

pub const scheme_policy: auth.SchemePolicy = .allow_loopback_http;

pub const invalid_session_message = i18n.mark("Your saved session expired or was signed out. Sign in again.");
pub const mismatched_session_message = i18n.mark("Saved session no longer matches this device. Sign in again.");
pub const corrupt_session_message = i18n.mark("Saved session data was invalid. Sign in again.");
pub const save_warning_message = i18n.mark("Could not update saved session in the system keyring.");

pub fn freeSecret(allocator: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

/// Zeroes every freed buffer so intermediate JSON copies of tokens do not linger in memory.
const ZeroingAllocator = struct {
    child: std.mem.Allocator,

    fn allocator(self: *ZeroingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        return new_len >= memory.len and self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const zeroing_instance: ZeroingAllocator = .{ .child = std.heap.c_allocator };
/// C allocator that wipes every buffer before freeing it.
pub const zeroing_gpa: std.mem.Allocator = @constCast(&zeroing_instance).allocator();

const StoredRecord = struct {
    v: u32,
    base_url: []const u8,
    user_id: []const u8,
    device_id: []const u8,
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    /// Protects the crypto store of this device. Absent in records saved by older versions.
    crypto_passphrase: ?[]const u8 = null,
    oauth_client_id: ?[]const u8 = null,
    oauth_token_endpoint: ?[]const u8 = null,
    oauth_revocation_endpoint: ?[]const u8 = null,

    fn oauth(self: StoredRecord) ?OAuth {
        return .{
            .client_id = self.oauth_client_id orelse return null,
            .token_endpoint = self.oauth_token_endpoint orelse return null,
            .revocation_endpoint = self.oauth_revocation_endpoint,
        };
    }
};

/// What it takes to refresh and revoke the tokens of a session that began with OAuth 2.0. The SDK
/// session does not carry it, so it travels beside. Null stands for a session of the legacy API.
pub const OAuth = struct {
    client_id: []const u8,
    token_endpoint: []const u8,
    revocation_endpoint: ?[]const u8 = null,

    pub fn clone(self: OAuth, allocator: std.mem.Allocator) error{OutOfMemory}!OAuth {
        const client_id = try allocator.dupe(u8, self.client_id);
        errdefer allocator.free(client_id);
        const token_endpoint = try allocator.dupe(u8, self.token_endpoint);
        errdefer allocator.free(token_endpoint);
        return .{
            .client_id = client_id,
            .token_endpoint = token_endpoint,
            .revocation_endpoint = if (self.revocation_endpoint) |url| try allocator.dupe(u8, url) else null,
        };
    }

    pub fn deinit(self: OAuth, allocator: std.mem.Allocator) void {
        allocator.free(self.client_id);
        allocator.free(self.token_endpoint);
        if (self.revocation_endpoint) |url| allocator.free(url);
    }
};

fn writeRecordJson(record: StoredRecord, writer: *std.Io.Writer) std.json.Stringify.Error!void {
    var w: std.json.Stringify = .{ .writer = writer };
    try w.beginObject();
    try w.objectField("v");
    try w.write(record.v);
    try w.objectField("base_url");
    try w.write(record.base_url);
    try w.objectField("user_id");
    try w.write(record.user_id);
    try w.objectField("device_id");
    try w.write(record.device_id);
    try w.objectField("access_token");
    try w.write(record.access_token);
    if (record.refresh_token) |token| {
        try w.objectField("refresh_token");
        try w.write(token);
    }
    inline for (.{ "crypto_passphrase", "oauth_client_id", "oauth_token_endpoint", "oauth_revocation_endpoint" }) |name| {
        if (@field(record, name)) |value| {
            try w.objectField(name);
            try w.write(value);
        }
    }
    try w.endObject();
}

/// Serializes a session into an exact-sized JSON buffer so no realloc leaves unzeroed copies.
/// Caller must release the returned slice with `freeSecret`.
pub fn encodeAlloc(allocator: std.mem.Allocator, s: *const auth.Session) error{ MissingDeviceId, OutOfMemory }![]u8 {
    return encodeRecord(allocator, s, null, null);
}

fn encodeRecord(allocator: std.mem.Allocator, s: *const auth.Session, passphrase: ?[]const u8, oauth: ?OAuth) error{ MissingDeviceId, OutOfMemory }![]u8 {
    const device_id = s.device_id orelse return error.MissingDeviceId;
    const record: StoredRecord = .{
        .v = 1,
        .base_url = s.base_url,
        .user_id = s.user_id,
        .device_id = device_id,
        .access_token = s.access_token,
        .refresh_token = s.refresh_token,
        .crypto_passphrase = passphrase,
        .oauth_client_id = if (oauth) |o| o.client_id else null,
        .oauth_token_endpoint = if (oauth) |o| o.token_endpoint else null,
        .oauth_revocation_endpoint = if (oauth) |o| o.revocation_endpoint else null,
    };
    var counter: std.Io.Writer.Discarding = .init(&.{});
    writeRecordJson(record, &counter.writer) catch unreachable;
    const out = try allocator.alloc(u8, @intCast(counter.fullCount()));
    errdefer freeSecret(allocator, out);
    var fixed: std.Io.Writer = .fixed(out);
    writeRecordJson(record, &fixed) catch unreachable;
    std.debug.assert(fixed.end == out.len);
    return out;
}

/// Parses and validates a stored credential payload through `auth.Session.init`.
pub fn decode(allocator: std.mem.Allocator, payload: []const u8) error{ InvalidPayload, OutOfMemory }!auth.Session {
    if (payload.len == 0 or payload.len > SecretStore.max_secret_bytes) return error.InvalidPayload;
    var zeroing: ZeroingAllocator = .{ .child = allocator };
    const doc = std.json.parseFromSlice(StoredRecord, zeroing.allocator(), payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPayload,
    };
    defer doc.deinit();
    const raw = doc.value;
    if (raw.v != 1 or raw.device_id.len == 0) return error.InvalidPayload;
    return auth.Session.init(allocator, .{
        .base_url = raw.base_url,
        .scheme_policy = scheme_policy,
        .user_id = raw.user_id,
        .access_token = raw.access_token,
        .device_id = raw.device_id,
        .refresh_token = raw.refresh_token,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPayload,
    };
}

/// The OAuth 2.0 part of a stored payload that `decode` accepts. Null for a legacy session.
pub fn decodeOAuth(allocator: std.mem.Allocator, payload: []const u8) error{ InvalidPayload, OutOfMemory }!?OAuth {
    var zeroing: ZeroingAllocator = .{ .child = allocator };
    const doc = std.json.parseFromSlice(StoredRecord, zeroing.allocator(), payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPayload,
    };
    defer doc.deinit();
    return if (doc.value.oauth()) |oauth| try oauth.clone(allocator) else null;
}

/// Saves a new sign-in. Keeps the crypto store passphrase if one is readable for the same device,
/// but a new device has none yet, so an unreadable record does not matter.
pub fn save(store: SecretStore, io: std.Io, allocator: std.mem.Allocator, s: *const auth.Session, oauth: ?OAuth) SecretStore.StoreError!void {
    const kept: Kept = loadKept(store, io, allocator, s) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => .{},
    };
    defer kept.deinit(allocator);
    return saveRecord(store, io, allocator, s, kept.passphrase, oauth);
}

/// Saves the rotated tokens of a remembered session, and keeps the rest of its record. Fails without
/// writing if that cannot be read, because losing its passphrase would make the crypto store unreadable.
pub fn saveRotated(store: SecretStore, io: std.Io, allocator: std.mem.Allocator, s: *const auth.Session) SecretStore.StoreError!void {
    const kept = try loadKept(store, io, allocator, s);
    defer kept.deinit(allocator);
    return saveRecord(store, io, allocator, s, kept.passphrase, kept.oauth);
}

fn saveRecord(store: SecretStore, io: std.Io, allocator: std.mem.Allocator, s: *const auth.Session, passphrase: ?[]const u8, oauth: ?OAuth) SecretStore.StoreError!void {
    const payload = encodeRecord(allocator, s, passphrase, oauth) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingDeviceId => return error.InvalidPayload,
    };
    defer freeSecret(allocator, payload);
    try store.save(io, payload);
}

/// What a record holds besides the session.
const Kept = struct {
    passphrase: ?[]u8 = null,
    oauth: ?OAuth = null,

    fn deinit(self: Kept, allocator: std.mem.Allocator) void {
        if (self.passphrase) |bytes| freeSecret(allocator, bytes);
        if (self.oauth) |oauth| oauth.deinit(allocator);
    }
};

/// Empty if nothing is saved for the device of `s`.
fn loadKept(store: SecretStore, io: std.Io, allocator: std.mem.Allocator, s: *const auth.Session) SecretStore.StoreError!Kept {
    const payload = switch (try store.load(io, allocator)) {
        .found => |payload| payload,
        .empty => return .{},
        .unavailable => return error.Unavailable,
        .failed => return error.Failed,
    };
    defer freeSecret(allocator, payload);
    var zeroing: ZeroingAllocator = .{ .child = allocator };
    const doc = std.json.parseFromSlice(StoredRecord, zeroing.allocator(), payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    defer doc.deinit();
    const record = doc.value;
    const device_id = s.device_id orelse return .{};
    if (!std.mem.eql(u8, record.base_url, s.base_url) or
        !std.mem.eql(u8, record.user_id, s.user_id) or
        !std.mem.eql(u8, record.device_id, device_id)) return .{};
    const oauth = if (record.oauth()) |oauth| try oauth.clone(allocator) else null;
    errdefer if (oauth) |o| o.deinit(allocator);
    const passphrase = record.crypto_passphrase orelse "";
    return .{ .passphrase = if (passphrase.len == 0) null else try allocator.dupe(u8, passphrase), .oauth = oauth };
}

/// Returns the crypto store passphrase of the device of `s`. Creates one if none is saved, and
/// saves it before returning, so that a store encrypted with it can always be opened again.
/// Release the result with `freeSecret`.
pub fn cryptoPassphrase(store: SecretStore, io: std.Io, allocator: std.mem.Allocator, s: *const auth.Session) SecretStore.StoreError![]u8 {
    const kept = try loadKept(store, io, allocator, s);
    defer if (kept.oauth) |oauth| oauth.deinit(allocator);
    if (kept.passphrase) |saved| return saved;
    var random: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &random);
    io.randomSecure(&random) catch return error.Failed;
    var hex = std.fmt.bytesToHex(random, .lower);
    defer std.crypto.secureZero(u8, &hex);
    const passphrase = try allocator.dupe(u8, &hex);
    errdefer freeSecret(allocator, passphrase);
    try saveRecord(store, io, allocator, s, passphrase, kept.oauth);
    return passphrase;
}

pub const AuthClass = enum {
    invalid_session,
    transient,
};

pub fn hasSoftLogout(err: matrix.errors.MatrixHttpError) bool {
    if (err.value.raw != .object) return false;
    const flag = err.value.raw.object.get("soft_logout") orelse return false;
    return flag == .bool and flag.bool;
}

pub fn isInvalidSessionMatrixError(err: matrix.errors.MatrixHttpError) bool {
    const code = err.value.errcode;
    if (err.value.status == 401) return true;
    return std.mem.eql(u8, code, "M_UNKNOWN_TOKEN") or
        std.mem.eql(u8, code, "M_MISSING_TOKEN") or
        std.mem.eql(u8, code, "M_USER_DEACTIVATED");
}

fn isPermanentAuthMatrixError(err: matrix.errors.MatrixHttpError) bool {
    if (isInvalidSessionMatrixError(err)) return true;
    if (err.value.status == 403 and std.mem.eql(u8, err.value.errcode, "M_FORBIDDEN")) return true;
    return false;
}

pub fn isRefreshableMatrixError(err: matrix.errors.MatrixHttpError) bool {
    return (err.value.status == 401 or std.mem.eql(u8, err.value.errcode, "M_UNKNOWN_TOKEN")) and
        !std.mem.eql(u8, err.value.errcode, "M_USER_DEACTIVATED") and
        !hasSoftLogout(err);
}

pub fn canRefreshAfter(reason: anytype) bool {
    return switch (reason) {
        .matrix_error => |e| isRefreshableMatrixError(e),
        .http_status => |status| status.status == 401,
        else => false,
    };
}

pub fn canRefreshSendFailure(reason: matrix.send.Failure) bool {
    return switch (reason) {
        .encryption_check => |c| canRefreshAfter(c),
        else => canRefreshAfter(reason),
    };
}

/// Distinguishes revoked/expired sessions from room-level 403 M_FORBIDDEN send denials.
pub fn isInvalidSessionSendFailure(reason: matrix.send.Failure) bool {
    return switch (reason) {
        .invalid_base_url, .insecure_base_url, .invalid_access_token => true,
        .matrix_error => |e| isInvalidSessionMatrixError(e),
        .http_status => |status| status.status == 401,
        .encryption_check => |c| switch (c) {
            .matrix_error => |e| isInvalidSessionMatrixError(e),
            .http_status => |status| status.status == 401,
            else => false,
        },
        else => false,
    };
}

pub fn classifyWhoamiFailure(reason: auth.WhoamiFailure) AuthClass {
    return switch (reason) {
        .invalid_base_url, .insecure_base_url, .invalid_access_token => .invalid_session,
        .matrix_error => |e| if (isPermanentAuthMatrixError(e)) .invalid_session else .transient,
        .http_status => |status| if (status.status == 401) .invalid_session else .transient,
        .transport, .response_too_large, .invalid_response => .transient,
    };
}

pub fn classifySyncFailure(reason: matrix.sync.Failure) AuthClass {
    return switch (reason) {
        .invalid_base_url, .insecure_base_url, .invalid_access_token => .invalid_session,
        .matrix_error => |e| if (isPermanentAuthMatrixError(e)) .invalid_session else .transient,
        .http_status => |status| if (status.status == 401) .invalid_session else .transient,
        .transport, .response_too_large, .invalid_response => .transient,
    };
}

pub fn classifyRefreshFailure(reason: auth.RefreshFailure) AuthClass {
    return switch (reason) {
        .invalid_base_url, .insecure_base_url, .invalid_refresh_token => .invalid_session,
        .matrix_error => |e| if (isPermanentAuthMatrixError(e) or
            (e.value.status == 404 and std.mem.eql(u8, e.value.errcode, "M_UNRECOGNIZED")))
            .invalid_session
        else
            .transient,
        .http_status => |status| if (status.status == 401 or status.status == 403 or status.status == 404) .invalid_session else .transient,
        .transport, .response_too_large, .invalid_response => .transient,
    };
}

/// Only an answer of the token endpoint that says so ends the session. Anything else may pass.
fn classifyTokenFailure(reason: matrix.oauth.TokenFailure) AuthClass {
    return switch (reason) {
        .invalid_endpoint, .insecure_endpoint, .invalid_request => .invalid_session,
        .oauth_error => |e| for ([_][]const u8{ "invalid_grant", "invalid_client", "unauthorized_client" }) |code| {
            if (std.mem.eql(u8, e.info.err, code)) break .invalid_session;
        } else .transient,
        .http_status, .response_too_large, .invalid_response, .transport => .transient,
    };
}

fn isAlreadyInvalidLogout(reason: auth.LogoutFailure) bool {
    return switch (reason) {
        .matrix_error => |e| e.value.status == 401 or
            std.mem.eql(u8, e.value.errcode, "M_UNKNOWN_TOKEN") or
            std.mem.eql(u8, e.value.errcode, "M_MISSING_TOKEN") or
            std.mem.eql(u8, e.value.errcode, "M_USER_DEACTIVATED"),
        .http_status => |status| status.status == 401,
        else => false,
    };
}

pub fn matchesIdentity(s: *const auth.Session, info: auth.Whoami) bool {
    const expected_device = s.device_id orelse return false;
    const actual_device = info.device_id orelse return false;
    return !info.is_guest and
        std.mem.eql(u8, info.user_id, s.user_id) and
        std.mem.eql(u8, actual_device, expected_device);
}

pub const RefreshResult = union(enum) {
    refreshed: struct { save_failed: bool },
    offline,
    invalid,
};

/// Refreshes `s` in place and immediately persists rotated tokens when `remembered` is true.
/// Caller must hold exclusive access to `s` (never run concurrently with `SyncClient.next`).
pub fn refreshAndSave(
    client: *matrix.HttpClient,
    io: std.Io,
    allocator: std.mem.Allocator,
    s: *auth.Session,
    store: SecretStore,
    remembered: bool,
    oauth: ?OAuth,
) auth.RefreshError!RefreshResult {
    const deadline = matrix.HttpClient.default_timeout.toDeadline(io);
    if (oauth) |o| {
        if (try refreshOAuth(client, allocator, s, o, deadline)) |class| return if (class == .invalid_session) .invalid else .offline;
    } else {
        var out = try s.refresh(client, allocator, .{ .timeout = deadline });
        defer out.deinit(allocator);
        if (out == .failed) return if (classifyRefreshFailure(out.failed) == .invalid_session) .invalid else .offline;
    }
    var save_failed = false;
    if (remembered) {
        saveRotated(store, io, allocator, s) catch {
            save_failed = true;
        };
    }
    return .{ .refreshed = .{ .save_failed = save_failed } };
}

/// Swaps the new tokens into `s`, as `Session.refresh` does. Returns null then, or the kind of failure.
fn refreshOAuth(client: *matrix.HttpClient, allocator: std.mem.Allocator, s: *auth.Session, oauth: OAuth, deadline: std.Io.Timeout) auth.RefreshError!?AuthClass {
    const refresh_token = s.refresh_token orelse return .invalid_session;
    var out = try matrix.oauth.refreshOAuthToken(client, allocator, oauth.token_endpoint, .{
        .client_id = oauth.client_id,
        .refresh_token = refresh_token,
    }, .{ .scheme_policy = s.scheme_policy, .timeout = deadline });
    defer out.deinit(allocator);
    switch (out) {
        .tokens => |*tokens| {
            // No allocation, so nothing can fail once the server has replaced the tokens. `out` wipes the old ones.
            std.mem.swap([]u8, &s.access_token, &tokens.access_token);
            if (tokens.refresh_token != null) std.mem.swap(?[]u8, &s.refresh_token, &tokens.refresh_token);
            s.expires_in_ms = tokens.expiresInMs();
            return null;
        },
        .failed => |reason| return classifyTokenFailure(reason),
    }
}

pub const VerifyOutcome = union(enum) {
    verified: struct { rotated: bool = false, save_failed: bool = false },
    offline: struct { rotated: bool = false, save_failed: bool = false },
    invalid: []const u8,
};

/// Confirms `s` belongs to the same user and device via `whoami`, refreshing once if expired.
pub fn verify(
    client: *matrix.HttpClient,
    io: std.Io,
    allocator: std.mem.Allocator,
    s: *auth.Session,
    store: SecretStore,
    remembered: bool,
    oauth: ?OAuth,
) error{ Canceled, ConcurrencyUnavailable, OutOfMemory }!VerifyOutcome {
    const deadline = matrix.HttpClient.default_timeout.toDeadline(io);
    var first = try s.whoami(client, allocator, .{ .timeout = deadline });
    defer first.deinit(allocator);
    switch (first) {
        .authenticated => |info| return if (matchesIdentity(s, info))
            .{ .verified = .{} }
        else
            .{ .invalid = mismatched_session_message },
        .failed => |reason| {
            if (canRefreshAfter(reason) and s.refresh_token != null) {
                switch (try refreshAndSave(client, io, allocator, s, store, remembered, oauth)) {
                    .refreshed => |ref| {
                        var second = try s.whoami(client, allocator, .{ .timeout = deadline });
                        defer second.deinit(allocator);
                        return switch (second) {
                            .authenticated => |info| if (matchesIdentity(s, info))
                                .{ .verified = .{ .rotated = true, .save_failed = ref.save_failed } }
                            else
                                .{ .invalid = mismatched_session_message },
                            .failed => |reason2| if (classifyWhoamiFailure(reason2) == .invalid_session)
                                .{ .invalid = invalid_session_message }
                            else
                                .{ .offline = .{ .rotated = true, .save_failed = ref.save_failed } },
                        };
                    },
                    .offline => return .{ .offline = .{} },
                    .invalid => return .{ .invalid = invalid_session_message },
                }
            }
            return if (classifyWhoamiFailure(reason) == .invalid_session)
                .{ .invalid = invalid_session_message }
            else
                .{ .offline = .{} };
        },
    }
}

pub const LogoutOutcome = union(enum) {
    logged_out: struct { clear_failed: bool = false },
    failed_transient: struct { save_failed: bool = false },
};

/// Signs out on the server (refreshing once if the access token expired) and clears saved credentials.
/// With OAuth 2.0 that is a revocation, which ends the device and needs no valid access token.
/// Caller must hold exclusive access to `s`.
pub fn logout(
    client: *matrix.HttpClient,
    io: std.Io,
    allocator: std.mem.Allocator,
    s: *auth.Session,
    store: SecretStore,
    remembered: bool,
    oauth: ?OAuth,
) error{ Canceled, ConcurrencyUnavailable, OutOfMemory }!LogoutOutcome {
    const deadline = matrix.HttpClient.default_timeout.toDeadline(io);
    if (oauth) |o| {
        // Revoking either token ends both. Without the endpoint, only the local sign-out is left.
        const endpoint = o.revocation_endpoint orelse return .{ .failed_transient = .{} };
        var revoked = try matrix.oauth.revokeToken(client, allocator, endpoint, .{
            .token = s.refresh_token orelse s.access_token,
            .client_id = o.client_id,
            .token_type_hint = if (s.refresh_token != null) .refresh_token else .access_token,
        }, .{ .scheme_policy = s.scheme_policy, .timeout = deadline });
        defer revoked.deinit(allocator);
        return if (revoked == .revoked) clearAfterLogout(store, io, remembered) else .{ .failed_transient = .{} };
    }
    var out = try s.logout(client, allocator, .{ .timeout = deadline });
    defer out.deinit(allocator);
    switch (out) {
        .logged_out => return clearAfterLogout(store, io, remembered),
        .failed => |reason| {
            if (canRefreshAfter(reason) and s.refresh_token != null) {
                switch (try refreshAndSave(client, io, allocator, s, store, remembered, oauth)) {
                    .refreshed => |ref| {
                        var retry = try s.logout(client, allocator, .{ .timeout = deadline });
                        defer retry.deinit(allocator);
                        return switch (retry) {
                            .logged_out => clearAfterLogout(store, io, remembered),
                            .failed => |reason2| if (isAlreadyInvalidLogout(reason2))
                                clearAfterLogout(store, io, remembered)
                            else
                                .{ .failed_transient = .{ .save_failed = ref.save_failed } },
                        };
                    },
                    .invalid => return clearAfterLogout(store, io, remembered),
                    .offline => return .{ .failed_transient = .{} },
                }
            }
            if (isAlreadyInvalidLogout(reason)) return clearAfterLogout(store, io, remembered);
            return .{ .failed_transient = .{} };
        },
    }
}

fn clearAfterLogout(store: SecretStore, io: std.Io, remembered: bool) LogoutOutcome {
    var clear_failed = false;
    if (remembered) {
        store.clear(io) catch {
            clear_failed = true;
        };
    }
    return .{ .logged_out = .{ .clear_failed = clear_failed } };
}

/// Computes the monotonic timestamp at which proactive refresh should run before expiry.
pub fn nextRefreshDeadline(io: std.Io, expires_in_ms: ?u64) ?std.Io.Timestamp {
    const ms = expires_in_ms orelse return null;
    if (ms == 0) return std.Io.Timestamp.now(io, .awake);
    const margin = @min(ms / 4, @as(u64, 30_000));
    const wait_ms = ms - margin;
    const clamped: i64 = @intCast(@min(wait_ms, @as(u64, std.math.maxInt(i64) / std.time.ns_per_ms)));
    return std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(clamped));
}

pub fn shouldRefreshProactively(io: std.Io, deadline: ?std.Io.Timestamp) bool {
    const target = deadline orelse return false;
    return std.Io.Timestamp.now(io, .awake).nanoseconds >= target.nanoseconds;
}

/// Loopback HTTP server helper for offline tests only (never referenced by production code).
pub const TestServer = struct {
    pub const Reply = struct {
        status: []const u8,
        body: []const u8,
        content_type: []const u8 = "application/json",
    };
    pub const Request = struct { method: []const u8, target: []const u8, auth: []const u8, body: []const u8 };
    /// Alternative to `Handler` that also sees the method.
    pub const RequestHandler = *const fn (*TestServer, Request) Reply;
    pub const Handler = *const fn (*TestServer, []const u8, []const u8, []const u8) Reply;

    io: std.Io,
    listener: std.Io.net.Server,
    task: std.Io.Future(void) = undefined,
    group: std.Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    handler: Handler,
    request_handler: ?RequestHandler = null,
    in_flight: std.atomic.Value(usize) = .init(0),
    overlap_detected: std.atomic.Value(bool) = .init(false),
    requests: std.atomic.Value(usize) = .init(0),
    whoami_calls: std.atomic.Value(usize) = .init(0),
    sync_calls: std.atomic.Value(usize) = .init(0),
    refresh_calls: std.atomic.Value(usize) = .init(0),
    logout_calls: std.atomic.Value(usize) = .init(0),
    send_calls: std.atomic.Value(usize) = .init(0),
    mode: std.atomic.Value(u8) = .init(0),
    userdata: ?*anyopaque = null,

    pub fn start(self: *TestServer, io: std.Io, handler: Handler) !void {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .io = io,
            .listener = try addr.listen(io, .{ .reuse_address = true }),
            .handler = handler,
        };
        errdefer self.listener.deinit(io);
        self.task = try io.concurrent(loop, .{self});
    }

    pub fn deinit(self: *TestServer) void {
        self.stopping.store(true, .release);
        self.task.cancel(self.io);
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
    }

    pub fn baseUrl(self: *const TestServer, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{self.listener.socket.address.getPort()});
    }

    fn loop(self: *TestServer) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch return;
            self.group.concurrent(self.io, handleConnTask, .{ self, stream }) catch {
                stream.close(self.io);
            };
        }
    }

    fn handleConnTask(self: *TestServer, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);
        handleConn(self, stream) catch {};
    }

    fn handleConn(self: *TestServer, stream: std.Io.net.Stream) !void {
        const prev = self.in_flight.fetchAdd(1, .acq_rel);
        if (prev != 0) self.overlap_detected.store(true, .release);
        defer _ = self.in_flight.fetchSub(1, .acq_rel);
        _ = self.requests.fetchAdd(1, .monotonic);

        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        var head: [4096]u8 = undefined;
        var head_len: usize = 0;
        while (true) {
            if (head_len >= head.len) return;
            var b: [1]u8 = undefined;
            reader.interface.readSliceAll(&b) catch return;
            head[head_len] = b[0];
            head_len += 1;
            if (head_len >= 4 and std.mem.eql(u8, head[head_len - 4 .. head_len], "\r\n\r\n")) break;
        }
        const first_line_end = std.mem.find(u8, head[0..head_len], "\r\n") orelse return;
        var parts = std.mem.splitScalar(u8, head[0..first_line_end], ' ');
        const method = parts.next() orelse return;
        const target = parts.next() orelse return;
        var auth_header: []const u8 = "";
        var content_len: usize = 0;
        var lines = std.mem.splitSequence(u8, head[first_line_end + 2 .. head_len - 4], "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            const name = line[0..colon];
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "authorization")) auth_header = val;
            if (std.ascii.eqlIgnoreCase(name, "content-length")) content_len = std.fmt.parseInt(usize, val, 10) catch 0;
        }
        if (content_len > 4 * 1024 * 1024) return;
        const body = try std.heap.c_allocator.alloc(u8, content_len);
        defer std.heap.c_allocator.free(body);
        reader.interface.readSliceAll(body) catch return;
        const reply = if (self.request_handler) |handle|
            handle(self, .{ .method = method, .target = target, .auth = auth_header, .body = body })
        else
            self.handler(self, target, auth_header, body);
        try writer.interface.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{
            reply.status,
            reply.content_type,
            reply.body.len,
            reply.body,
        });
        try writer.interface.flush();
    }
};

test "session encode and decode roundtrip through Session.init and reject invalid records" {
    const a = std.testing.allocator;
    var original = try auth.Session.init(a, .{
        .base_url = "https://matrix.example.org/",
        .scheme_policy = scheme_policy,
        .user_id = "@alice:example.org",
        .device_id = "DEV1",
        .access_token = "tok_access_1",
        .refresh_token = "tok_refresh_1",
    });
    defer original.deinit(a);

    const payload = try encodeAlloc(a, &original);
    defer freeSecret(a, payload);

    var restored = try decode(a, payload);
    defer restored.deinit(a);
    try std.testing.expectEqualStrings("https://matrix.example.org", restored.base_url);
    try std.testing.expectEqualStrings("@alice:example.org", restored.user_id);
    try std.testing.expectEqualStrings("DEV1", restored.device_id.?);
    try std.testing.expectEqualStrings("tok_access_1", restored.access_token);
    try std.testing.expectEqualStrings("tok_refresh_1", restored.refresh_token.?);

    try std.testing.expectError(error.InvalidPayload, decode(a, ""));
    try std.testing.expectError(error.InvalidPayload, decode(a, "{}"));
    // Remote HTTP must be rejected by Session.init.
    try std.testing.expectError(error.InvalidPayload, decode(a,
        \\{"v":1,"base_url":"http://matrix.example.org","user_id":"@a:e.org","device_id":"D1","access_token":"tok"}
    ));
    // Unsupported schema version or missing device_id must be rejected.
    try std.testing.expectError(error.InvalidPayload, decode(a,
        \\{"v":2,"base_url":"https://matrix.example.org","user_id":"@a:e.org","device_id":"D1","access_token":"tok"}
    ));
    try std.testing.expectError(error.InvalidPayload, decode(a,
        \\{"v":1,"base_url":"https://matrix.example.org","user_id":"@a:e.org","device_id":"","access_token":"tok"}
    ));
}

test "a record with long tokens is kept whole" {
    const a = std.testing.allocator;
    // Longer than a Windows credential (2560 bytes), which is why that system uses a file.
    const token: [2000]u8 = @splat('t');
    var source = try auth.Session.init(a, .{
        .base_url = "https://matrix.example.invalid",
        .scheme_policy = scheme_policy,
        .user_id = "@synthetic:example.invalid",
        .access_token = &token,
        .device_id = "SYNTHDEV1",
        .refresh_token = &token,
    });
    defer source.deinit(a);
    const payload = try encodeAlloc(a, &source);
    defer freeSecret(a, payload);
    try std.testing.expect(payload.len > 2560 and payload.len <= SecretStore.max_secret_bytes);
    var restored = try decode(a, payload);
    defer restored.deinit(a);
    try std.testing.expectEqualStrings(&token, restored.access_token);
    try std.testing.expectEqualStrings(&token, restored.refresh_token.?);
}

test "crypto passphrase is created once, survives token saves, and is bound to its device" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fake: SecretStore.Fake = .{ .allocator = a };
    defer fake.deinit();
    var s = try auth.Session.init(a, .{
        .base_url = "https://matrix.example.org",
        .scheme_policy = scheme_policy,
        .user_id = "@alice:example.org",
        .device_id = "DEV1",
        .access_token = "tok_access_1",
    });
    defer s.deinit(a);
    // A record written by a version without encryption support.
    const legacy = try encodeAlloc(a, &s);
    defer freeSecret(a, legacy);
    try std.testing.expect(std.mem.find(u8, legacy, "crypto_passphrase") == null);
    try fake.seed(io, legacy);

    // Without a durable copy, the passphrase must not be used.
    fake.fail_save = true;
    try std.testing.expectError(error.Failed, cryptoPassphrase(fake.store(), io, a, &s));
    fake.fail_save = false;

    const first = try cryptoPassphrase(fake.store(), io, a, &s);
    defer freeSecret(a, first);
    try std.testing.expectEqual(64, first.len);
    try save(fake.store(), io, a, &s, null);
    try saveRotated(fake.store(), io, a, &s);
    const second = try cryptoPassphrase(fake.store(), io, a, &s);
    defer freeSecret(a, second);
    try std.testing.expectEqualStrings(first, second);

    // The record still restores the session.
    const payload = (try fake.readCopyAlloc(io, a)).?;
    defer freeSecret(a, payload);
    var restored = try decode(a, payload);
    defer restored.deinit(a);
    try std.testing.expectEqualStrings("tok_access_1", restored.access_token);

    // An unreadable record must not be overwritten, which would lose the passphrase.
    fake.fail_load = true;
    try std.testing.expectError(error.Failed, saveRotated(fake.store(), io, a, &s));
    fake.fail_load = false;

    var other = try auth.Session.init(a, .{
        .base_url = "https://matrix.example.org",
        .scheme_policy = scheme_policy,
        .user_id = "@alice:example.org",
        .device_id = "DEV2",
        .access_token = "tok_access_2",
    });
    defer other.deinit(a);
    const third = try cryptoPassphrase(fake.store(), io, a, &other);
    defer freeSecret(a, third);
    try std.testing.expect(!std.mem.eql(u8, first, third));
}

test "verify matches identity, rejects mismatched device or user, and separates offline from invalid" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *TestServer, target: []const u8, _: []const u8, _: []const u8) TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/whoami")) {
                _ = s.whoami_calls.fetchAdd(1, .monotonic);
                return switch (s.mode.load(.acquire)) {
                    0 => .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\"}" },
                    1 => .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"OTHERDEV\"}" },
                    2 => .{ .status = "200 OK", .body = "{\"user_id\":\"@bob:matrix.test\",\"device_id\":\"DEV1\"}" },
                    3 => .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\"}" },
                    4 => .{ .status = "503 Service Unavailable", .body = "{}" },
                    5 => .{ .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"slow down\"}" },
                    6 => .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" },
                    7 => .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_USER_DEACTIVATED\",\"error\":\"deactivated\"}" },
                    else => .{ .status = "500 Internal Server Error", .body = "{}" },
                };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var client = matrix.HttpClient.init(a, io);
    defer client.deinit();

    var session = try auth.Session.init(a, .{
        .base_url = base_url,
        .scheme_policy = scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_1",
    });
    defer session.deinit(a);

    server.mode.store(0, .release);
    try std.testing.expect((try verify(&client, io, a, &session, .unavailable, false, null)) == .verified);

    server.mode.store(1, .release);
    try std.testing.expectEqualStrings(mismatched_session_message, (try verify(&client, io, a, &session, .unavailable, false, null)).invalid);

    server.mode.store(2, .release);
    try std.testing.expectEqualStrings(mismatched_session_message, (try verify(&client, io, a, &session, .unavailable, false, null)).invalid);

    server.mode.store(3, .release);
    try std.testing.expectEqualStrings(mismatched_session_message, (try verify(&client, io, a, &session, .unavailable, false, null)).invalid);

    server.mode.store(4, .release);
    try std.testing.expect((try verify(&client, io, a, &session, .unavailable, false, null)) == .offline);

    server.mode.store(5, .release);
    try std.testing.expect((try verify(&client, io, a, &session, .unavailable, false, null)) == .offline);

    server.mode.store(6, .release);
    try std.testing.expectEqualStrings(invalid_session_message, (try verify(&client, io, a, &session, .unavailable, false, null)).invalid);

    server.mode.store(7, .release);
    try std.testing.expectEqualStrings(invalid_session_message, (try verify(&client, io, a, &session, .unavailable, false, null)).invalid);
}

test "verify refreshes expired token, persists rotated tokens, and respects soft_logout" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *TestServer, target: []const u8, auth_header: []const u8, body: []const u8) TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/whoami")) {
                _ = s.whoami_calls.fetchAdd(1, .monotonic);
                if (s.mode.load(.acquire) == 1) {
                    return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"soft\",\"soft_logout\":true}" };
                }
                if (std.mem.eql(u8, auth_header, "Bearer tok_rotated")) {
                    return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\"}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
            }
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = s.refresh_calls.fetchAdd(1, .monotonic);
                if (std.mem.find(u8, body, "ref_1") != null) {
                    return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_rotated\",\"refresh_token\":\"ref_2\",\"expires_in_ms\":60000}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"bad refresh\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var client = matrix.HttpClient.init(a, io);
    defer client.deinit();

    var fake: SecretStore.Fake = .{ .allocator = a };
    defer fake.deinit();

    var session = try auth.Session.init(a, .{
        .base_url = base_url,
        .scheme_policy = scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_expired",
        .refresh_token = "ref_1",
    });
    defer session.deinit(a);

    // soft_logout must NOT call /refresh.
    server.mode.store(1, .release);
    try std.testing.expect((try verify(&client, io, a, &session, fake.store(), true, null)) == .invalid);
    try std.testing.expectEqual(@as(usize, 0), server.refresh_calls.load(.acquire));

    // Normal expired access token refreshes, updates session in place, and persists rotated tokens.
    server.mode.store(0, .release);
    const out = try verify(&client, io, a, &session, fake.store(), true, null);
    try std.testing.expect(out == .verified and out.verified.rotated and !out.verified.save_failed);
    try std.testing.expectEqualStrings("tok_rotated", session.access_token);
    try std.testing.expectEqualStrings("ref_2", session.refresh_token.?);

    const saved = (try fake.readCopyAlloc(io, a)).?;
    defer freeSecret(a, saved);
    var decoded = try decode(a, saved);
    defer decoded.deinit(a);
    try std.testing.expectEqualStrings("tok_rotated", decoded.access_token);
    try std.testing.expectEqualStrings("ref_2", decoded.refresh_token.?);
}

test "logout refreshes expired token before revoking and clears saved credentials" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *TestServer, target: []const u8, auth_header: []const u8, _: []const u8) TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/logout")) {
                _ = s.logout_calls.fetchAdd(1, .monotonic);
                if (s.mode.load(.acquire) == 1) return .{ .status = "503 Service Unavailable", .body = "{}" };
                if (std.mem.eql(u8, auth_header, "Bearer tok_new")) return .{ .status = "200 OK", .body = "{}" };
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
            }
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = s.refresh_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_new\",\"refresh_token\":\"ref_new\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var client = matrix.HttpClient.init(a, io);
    defer client.deinit();

    var fake: SecretStore.Fake = .{ .allocator = a };
    defer fake.deinit();

    var session = try auth.Session.init(a, .{
        .base_url = base_url,
        .scheme_policy = scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_old",
        .refresh_token = "ref_old",
    });
    defer session.deinit(a);
    try save(fake.store(), io, a, &session, null);

    // Transient failure preserves saved credentials.
    server.mode.store(1, .release);
    try std.testing.expect((try logout(&client, io, a, &session, fake.store(), true, null)) == .failed_transient);
    try std.testing.expect(fake.hasSaved(io));

    // Expired token refreshes, completes logout, and clears saved credentials.
    server.mode.store(0, .release);
    const out = try logout(&client, io, a, &session, fake.store(), true, null);
    try std.testing.expect(out == .logged_out and !out.logged_out.clear_failed);
    try std.testing.expect(!fake.hasSaved(io));
    try std.testing.expectEqual(@as(usize, 1), server.refresh_calls.load(.acquire));
}
