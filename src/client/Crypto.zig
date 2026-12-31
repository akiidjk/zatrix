//! End-to-end encryption of one device. The worker's step and the timeline reader share it, and
//! `mutex` serializes every use of the machine. Builds without `-Dcrypto` report `disabled` and
//! refuse every operation, so encrypted rooms stay read-only.
//!
//! The crypto store is a SQLite directory next to the cache, encrypted with a passphrase that only
//! the system keyring holds. A session that is not remembered keeps its keys in memory.
const std = @import("std");
const build_options = @import("build_options");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const SecretStore = @import("../SecretStore.zig");
const session_mod = @import("../session.zig");
const Inbox = @import("../Inbox.zig");
const Action = @import("Action.zig");
const Media = @import("Media.zig");
const Crypto = @This();
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Failure = Action.Failure;
const Session = matrix.auth.Session;

pub const enabled = build_options.crypto_enabled;
const mc = if (enabled) @import("matrix_crypto") else struct {};

const max_flows = 32;
const max_cache_bytes = 8 * 1024 * 1024;
const max_key_file_bytes = 64 * 1024 * 1024;
const flush_retry_ms = 30_000;
const encrypted_type = "m.room.encrypted";

pub const Status = enum(u8) {
    /// Built without encryption support.
    disabled,
    /// Not opened yet.
    closed,
    ready,
    /// The keyring did not provide or save the passphrase. `Worker.retry` tries again.
    locked,
    /// The crypto store cannot be opened. Its keys stay on disk and are never replaced.
    failed,
};

pub const LocalTrust = if (enabled) mc.verification.LocalTrust else enum { verified, blacklisted, ignored, unset };
pub const UserTrust = if (enabled) mc.verification.UserTrust else enum { verify, pin, withdraw };
pub const VerificationAction = if (enabled) mc.verification.Action else enum { accept_request, start_sas, accept_sas, confirm, cancel, mismatch, confirm_scanning };
pub const CrossSigningStatus = if (enabled) mc.verification.CrossSigningStatus else struct {
    has_master: bool,
    has_self_signing: bool,
    has_user_signing: bool,
    is_complete: bool,
};
pub const UserIdentity = if (enabled) mc.verification.UserIdentity else struct {
    user_id: Text,
    master_key: ?Text,
    is_own: bool,
    is_verified: bool,
    was_previously_verified: bool,
    has_verification_violation: bool,
    needs_approval: bool,
};
pub const Device = if (enabled) mc.verification.Device else struct {
    user_id: Text,
    device_id: Text,
    display_name: ?Text,
    ed25519: ?Text,
    local_trust: LocalTrust,
    is_verified: bool,
    is_cross_signing_trusted: bool,
    is_cross_signed_by_owner: bool,
    is_deleted: bool,
};
/// A verification flow. `emojis` and `decimals` are set while the users compare them.
pub const Verification = if (enabled) mc.verification.State else struct {
    flow_id: Text,
    other_user_id: Text,
    other_device_id: ?Text,
    room_id: ?Text,
    phase: Phase,
    we_started: bool,
    is_self_verification: bool,
    emojis: ?[7]Emoji,
    decimals: ?[3]u16,
    cancel_info: ?struct { code: Text, reason: Text, cancelled_by_us: bool },
    can_show_qr: bool = false,
    can_scan_qr: bool = false,

    pub const Emoji = struct { index: u8, symbol: Text, description: Text };
    pub const Phase = enum { requested, received, ready, started, start_received, accepted, keys_exchanged, qr_scanned, qr_reciprocated, confirmed, done, cancelled };
};
/// What a scanner sees. Draw it with `ui/QrView.zig`.
pub const QrCode = if (enabled) mc.verification.QrCode else struct {
    payload: []u8,
    modules: []u8,
    width: usize,

    pub fn init(_: std.mem.Allocator, _: Text) error{CryptoDisabled}!QrCode {
        return error.CryptoDisabled;
    }

    pub fn deinit(_: *QrCode, _: std.mem.Allocator) void {}

    pub fn isDark(_: QrCode, _: usize, _: usize) bool {
        return false;
    }
};
pub const ImportResult = if (enabled) mc.backup.ImportResult else struct { imported: usize, total: usize, failed: usize };
const backup_algorithm = "m.megolm_backup.v1.curve25519-aes-sha2";
pub const RecoverState = if (enabled) mc.backup.Recovered.State else enum { recovered, missing, mismatched };

pub const BackupStatus = struct {
    /// Version that this device backs up to. Null while the backup is off.
    version: ?Text,
    /// Room keys on this device, and how many of them are in the backup.
    total: usize,
    backed_up: usize,
    /// Version on the server, if it could be asked.
    server_version: ?Text = null,
    /// Another client replaced or deleted the backup, which turned it off on this device.
    replaced: bool = false,
    /// The secret storage of the account holds the key of a backup, so its recovery key opens it.
    recoverable: bool = false,
};
pub const Recovered = struct { backup: RecoverState, cross_signing: RecoverState, keys: ImportResult };
pub const Bootstrap = struct {
    /// Account password. Used only if the server asks for it.
    password: ?Text = null,
    /// Replaces the identity of the account. Needed if another device created it and cannot verify this one.
    reset: bool = false,
};
pub const EnableBackup = struct {
    /// Recovery key of existing secret storage. Null creates a new key.
    recovery_key: ?Text = null,
    /// Replaces the backup and secret storage of other clients.
    replace: bool = false,
};

/// How far the sender of a decrypted message is trusted. Only `verified` deserves no warning.
pub const Trust = enum {
    /// Not a decrypted message.
    none,
    verified,
    /// The device belongs to its owner, whom we did not verify.
    unverified_identity,
    /// The owner did not sign the device.
    unsigned_device,
    unknown_device,
    /// The key came from a backup or a file, which does not prove who sent the message.
    unauthenticated_key,
    /// We verified the sender, whose identity changed since.
    identity_changed,
    mismatched_sender,
};

pub const DecryptError = enum {
    crypto_disabled,
    crypto_unavailable,
    /// Usually this device has no key for the message. The backend does not tell that apart from a damaged one.
    undecryptable,
    /// Not a valid encrypted event.
    invalid,
};

pub const Decrypted = union(enum) {
    event: struct { value: std.json.Value, trust: Trust },
    failed: DecryptError,
};

const Engine = struct { machine: *mc.Machine, client: mc.Client };
const Flow = struct {
    user_id: []u8,
    flow_id: []u8,
    /// Last state as JSON, because the machine soon forgets a finished flow.
    finished: ?[]u8 = null,
};

/// A backup whose recovery key the server did not confirm. It is not safe to call it recoverable, and
/// only the same key can finish it.
// ponytail: lives in memory, so after a restart only `isBackupRecoverable` tells. Keep a mark in the
// crypto store if that is not enough.
const Unfinished = struct {
    /// Both owned by `zeroing_gpa`.
    version: []u8,
    key: mc.backup.RecoveryKey,
    /// The user typed the key, so it is not a new one to show.
    known: bool,
    replace: bool,
    /// The default key of the secret storage that the user agreed to replace. Owned by `zeroing_gpa`.
    replaced_key: ?[]u8,
};

status: std.atomic.Value(Status) = .init(if (enabled) .closed else .disabled),
mutex: std.Io.Mutex = .init,
engine: if (enabled) ?Engine else void = if (enabled) null else {},
flows: std.ArrayList(Flow) = .empty,
flush_needed: bool = false,
flush_retry_ms_at: std.atomic.Value(i64) = .init(0),
/// Pending `markAllTrackedUsersAsDirty` obligation after a Sliding Sync connection reset or
/// fallback to `/v3/sync`. Persists across locked/closed store and transient errors until applied.
dirty_tracked_users_pending: std.atomic.Value(bool) = .init(false),
/// True while a tracked-user device-list invalidation has not yet finished flushing outgoing
/// key-query requests; blocks encrypted sends so messages are never encrypted to stale devices.
device_lists_stale: std.atomic.Value(bool) = .init(false),
backup_replaced: bool = false,
unfinished: if (enabled) ?Unfinished else void = if (enabled) null else {},
/// Decrypted events by room and event ID, so that timelines do not wait for `mutex` during a send.
cache: std.StringHashMapUnmanaged([]u8) = .empty,
cache_bytes: usize = 0,
cache_mutex: std.Io.Mutex = .init,

pub fn getStatus(self: *const Crypto) Status {
    return self.status.load(.acquire);
}

/// Makes the next work step open the store again and immediately retry any pending flush.
pub fn retry(self: *Crypto) void {
    _ = self.status.cmpxchgStrong(.locked, .closed, .acq_rel, .acquire);
    _ = self.status.cmpxchgStrong(.failed, .closed, .acq_rel, .acquire);
    self.flush_retry_ms_at.store(0, .release);
}

/// No other use may be running or follow.
pub fn deinit(self: *Crypto) void {
    if (enabled) if (self.engine) |*engine| {
        engine.client.deinit();
        engine.machine.deinit() catch {};
    };
    if (enabled) self.dropUnfinished();
    for (self.flows.items) |flow| freeFlow(flow);
    self.flows.deinit(gpa);
    self.clearCacheLocked();
    self.cache.deinit(session_mod.zeroing_gpa);
    self.* = .{};
}

fn dropUnfinished(self: *Crypto) void {
    const old = if (self.unfinished) |*old| old else return;
    session_mod.zeroing_gpa.free(old.version);
    if (old.replaced_key) |id| session_mod.zeroing_gpa.free(id);
    old.key.deinit(session_mod.zeroing_gpa);
    self.unfinished = null;
}

fn freeFlow(flow: Flow) void {
    gpa.free(flow.user_id);
    gpa.free(flow.flow_id);
    if (flow.finished) |json| gpa.free(json);
}

pub const OpenContext = struct {
    key: Inbox.CacheKey,
    session: *const Session,
    secrets: SecretStore,
    remembered: bool,
    db: *Store,
    rooms: *const matrix.SyncStore,
};

/// Opens the store once. Blocks on the keyring and on key derivation. The result is `status`.
pub fn open(self: *Crypto, io: std.Io, ctx: OpenContext) void {
    if (!enabled) return;
    if (self.getStatus() != .closed) return;
    self.status.store(self.openLocked(io, ctx), .release);
}

fn openLocked(self: *Crypto, io: std.Io, ctx: OpenContext) Status {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const key = ctx.key;
    const machine = if (ctx.remembered) blk: {
        const passphrase = session_mod.cryptoPassphrase(ctx.secrets, io, gpa, ctx.session) catch return .locked;
        defer session_mod.freeSecret(gpa, passphrase);
        const path = key.path(".crypto") catch return .failed;
        defer gpa.free(path);
        break :blk mc.Machine.openSqlite(path, passphrase, key.user_id, key.device_id) catch return .failed;
    } else mc.Machine.openMemory(key.user_id, key.device_id) catch return .failed;
    self.engine = .{ .machine = machine, .client = .init(gpa, machine) };
    self.prepare(io, ctx) catch {
        self.engine.?.client.deinit();
        machine.deinit() catch {};
        self.engine = null;
        return .failed;
    };
    if (self.dirty_tracked_users_pending.load(.acquire)) {
        if (self.engine.?.client.markAllTrackedUsersAsDirty(io)) |_| {
            self.dirty_tracked_users_pending.store(false, .release);
        } else |_| {}
    }
    self.flush_needed = true;
    return .ready;
}

fn prepare(self: *Crypto, io: std.Io, ctx: OpenContext) !void {
    try self.engine.?.client.setQrMethods(io, .{ .show = true, .scan = true });
    try self.catchUp(io, ctx);
}

/// Processes to-device messages saved while the machine was not open, and asks for the devices of
/// the members of encrypted rooms, because their changes were not recorded either.
/// ponytail: queries every member at each start. Save a marker if that gets slow in large rooms.
fn catchUp(self: *Crypto, io: std.Io, ctx: OpenContext) !void {
    const machine = self.engine.?.machine;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const saved = (try ctx.db.toDevice(a)).items;
    if (saved.len != 0) {
        var json: std.Io.Writer.Allocating = .init(a);
        for (saved, 0..) |message, index| {
            try json.writer.writeAll(if (index == 0) "[" else ",");
            try json.writer.writeAll(message.event.bytes);
        }
        try json.writer.writeByte(']');
        const processed = try machine.receiveSyncChanges(a, .{ .to_device_json = json.written() });
        self.trackRequests(a, processed) catch {};
        try ctx.db.deleteToDevice(saved[saved.len - 1].id);
    }

    var users: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (ctx.rooms.rooms.values()) |*room| if (isEncrypted(room)) try addMembers(a, room, &users);
    if (users.count() == 0) return;
    const users_json = try std.json.Stringify.valueAlloc(a, users.keys(), .{});
    try machine.updateTrackedUsers(users_json);
    try self.engine.?.client.queueRequests(io, try machine.queryKeys(a, users_json));
}

pub fn isEncrypted(room: *const matrix.SyncStore.Room) bool {
    return room.stateEvent("m.room.encryption", "") != null;
}

fn addMembers(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, users: *std.StringArrayHashMapUnmanaged(void)) !void {
    for (room.state.keys(), room.state.values()) |key, event| {
        if (!std.mem.eql(u8, key.event_type, "m.room.member")) continue;
        const doc = matrix.parseJson(gpa, event.bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer doc.deinit();
        const membership = Inbox.string(Inbox.field(doc.value, "content") orelse continue, "membership") orelse continue;
        if (std.mem.eql(u8, membership, "join") or std.mem.eql(u8, membership, "invite")) {
            _ = try users.getOrPutValue(a, key.state_key, {});
        }
    }
}

/// Gives a sync to the machine, then saves it. This order matters: the server deletes to-device
/// messages once the saved position moves on, and they carry room keys. After an error nothing is
/// saved, and the same sync must be repeated. Run it where cancellation cannot reach.
pub fn commit(self: *Crypto, io: std.Io, db: *Store, update: *const matrix.SyncClient.Update, rooms: *const matrix.SyncStore) !void {
    return self.commitWith(io, db, update, rooms, saveProcessed);
}

/// Non-blocking signal (safe from the UI thread, e.g. on `M_UNKNOWN_POS`) that tracked users'
/// device lists are stale and must be invalidated and re-queried before encrypted sends resume.
pub fn markRefreshRequired(self: *Crypto) void {
    if (!enabled) return;
    self.dirty_tracked_users_pending.store(true, .release);
    self.device_lists_stale.store(true, .release);
    self.flush_retry_ms_at.store(0, .release);
}

pub fn hasStaleDeviceLists(self: *const Crypto) bool {
    return enabled and (self.dirty_tracked_users_pending.load(.acquire) or self.device_lists_stale.load(.acquire));
}

/// Records that tracked users' device lists must be invalidated and re-queried before encrypted
/// sends resume (e.g., after an MSC4186 connection reset or fallback to `/v3/sync`). If the store
/// is locked/closed or the machine call fails, the obligation stays pending and blocks encrypted
/// sends until both invalidation and `flush()` succeed.
pub fn requireTrackedUsersRefresh(self: *Crypto, io: std.Io) void {
    if (!enabled) return;
    self.dirty_tracked_users_pending.store(true, .release);
    self.device_lists_stale.store(true, .release);
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.flush_needed = true;
    self.flush_retry_ms_at.store(0, .release);
    if (self.getStatus() != .ready) return;
    const engine = if (self.engine) |*e| e else return;
    if (engine.client.markAllTrackedUsersAsDirty(io)) |_| {
        self.dirty_tracked_users_pending.store(false, .release);
    } else |_| {}
}

/// The machine has already stored what the to-device messages contained.
fn saveProcessed(db: *Store, a: std.mem.Allocator, changes: matrix.SyncStore.Changes) Store.SaveError!void {
    var rest = changes;
    rest.to_device = &.{};
    return db.save(a, rest);
}

/// `commit` with another save function, to test its failure.
pub fn commitWith(self: *Crypto, io: std.Io, db: *Store, update: *const matrix.SyncClient.Update, rooms: *const matrix.SyncStore, comptime saveFn: anytype) !void {
    // Keeps the to-device messages in the cache until the crypto store can be opened.
    if (!enabled or self.getStatus() != .ready) return db.save(gpa, update.changes);
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const engine = &self.engine.?;
    var outcome = try mc.replay.applyUpdate(&engine.client, io, gpa, update, db, saveFn, null);
    defer outcome.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    switch (outcome) {
        .committed => |result| self.trackRequests(a, result.processed_to_device) catch {},
        .commit_failed => |failure| {
            // Olm decrypts a message only once, so a repeated sync cannot announce these flows.
            self.trackRequests(a, failure.processed_to_device) catch {};
            return failure.err;
        },
    }
    self.flush_needed = true;
    // Trust of cached messages depends on the devices of their senders.
    if (update.response.batch().device_lists.changed.len != 0) self.clearCache(io);
    self.learnRooms(io, a, update.changes.rooms, rooms) catch {};
}

/// Tracks the devices of new members, and passes verification events to the machine.
fn learnRooms(self: *Crypto, io: std.Io, a: std.mem.Allocator, changes: []const matrix.SyncStore.RoomChange, rooms: *const matrix.SyncStore) !void {
    const engine = &self.engine.?;
    var users: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (changes) |change| {
        const room = rooms.rooms.getPtr(change.room_id) orelse continue;
        if (room.membership != .join) continue;
        if (change.state.len != 0 and isEncrypted(room)) try addMembers(a, room, &users);
        for (change.timeline) |item| {
            const doc = matrix.parseJson(a, item.event.bytes) catch continue;
            var event = doc.value;
            if (std.mem.eql(u8, Inbox.string(event, "type") orelse continue, encrypted_type)) {
                event = switch (try self.decryptLocked(io, a, change.room_id, item.event_id, item.event, true)) {
                    .event => |decrypted| decrypted.value,
                    .failed => continue,
                };
            }
            const kind = Inbox.string(event, "type") orelse continue;
            const content = Inbox.field(event, "content") orelse continue;
            const is_request = std.mem.eql(u8, kind, "m.room.message") and
                std.mem.eql(u8, Inbox.string(content, "msgtype") orelse "", "m.key.verification.request");
            if (!is_request and !std.mem.startsWith(u8, kind, "m.key.verification.")) continue;
            const json = try std.json.Stringify.valueAlloc(a, event, .{});
            engine.client.receiveRoomVerificationEvent(io, change.room_id, json) catch continue;
            if (is_request) if (Inbox.string(event, "sender")) |sender| try self.track(sender, item.event_id);
        }
    }
    if (users.count() != 0) try engine.machine.updateTrackedUsers(try std.json.Stringify.valueAlloc(a, users.keys(), .{}));
}

/// Finds verification requests in the result of `receiveSyncChanges`.
fn trackRequests(self: *Crypto, a: std.mem.Allocator, processed: Text) !void {
    const doc = try matrix.parseJson(a, processed);
    if (doc.value != .array) return;
    for (doc.value.array.items) |item| {
        const event = Inbox.field(item, "event") orelse continue;
        if (!std.mem.eql(u8, Inbox.string(event, "type") orelse continue, "m.key.verification.request")) continue;
        const flow_id = Inbox.string(Inbox.field(event, "content") orelse continue, "transaction_id") orelse continue;
        try self.track(Inbox.string(event, "sender") orelse continue, flow_id);
    }
}

fn track(self: *Crypto, user_id: Text, flow_id: Text) !void {
    for (self.flows.items) |flow| {
        if (std.mem.eql(u8, flow.user_id, user_id) and std.mem.eql(u8, flow.flow_id, flow_id)) return;
    }
    if (self.flows.items.len == max_flows) freeFlow(self.flows.orderedRemove(0));
    try self.flows.ensureUnusedCapacity(gpa, 1);
    const user = try gpa.dupe(u8, user_id);
    errdefer gpa.free(user);
    self.flows.appendAssumeCapacity(.{ .user_id = user, .flow_id = try gpa.dupe(u8, flow_id) });
}

/// State of the latest verification flows, finished ones included, newest last. Allocates from the arena `a`.
pub fn verifications(self: *Crypto, io: std.Io, a: std.mem.Allocator) ![]const Verification {
    if (!enabled or self.getStatus() != .ready or self.flows.items.len == 0) return &.{};
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    var out: std.ArrayList(Verification) = .empty;
    var index: usize = 0;
    while (index < self.flows.items.len) {
        const flow = &self.flows.items[index];
        if (flow.finished) |json| {
            try out.append(a, try std.json.parseFromSliceLeaky(Verification, a, json, .{}));
            index += 1;
            continue;
        }
        const state = try self.engine.?.client.verificationState(io, a, flow.user_id, flow.flow_id);
        if (state.value) |value| {
            if (value.isDone() or value.isCancelled()) flow.finished = try std.json.Stringify.valueAlloc(gpa, value, .{});
            try out.append(a, value);
            index += 1;
        } else freeFlow(self.flows.orderedRemove(index));
    }
    return out.items;
}

/// Decrypts an `m.room.encrypted` event. The result lives in the arena `a`.
pub fn decrypt(self: *Crypto, io: std.Io, a: std.mem.Allocator, room_id: Text, event_id: Text, raw: matrix.sync.RawEvent) error{ Canceled, OutOfMemory }!Decrypted {
    if (!enabled) return .{ .failed = .crypto_disabled };
    if (try self.cached(io, a, room_id, event_id)) |hit| return hit;
    if (self.getStatus() != .ready) return .{ .failed = .crypto_unavailable };
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    return self.decryptLocked(io, a, room_id, event_id, raw, true);
}

/// Like `decrypt`, without keeping the plaintext: a scan of history would flush the cache.
pub fn decryptUncached(self: *Crypto, io: std.Io, a: std.mem.Allocator, room_id: Text, event_id: Text, raw: matrix.sync.RawEvent) error{ Canceled, OutOfMemory }!Decrypted {
    if (!enabled) return .{ .failed = .crypto_disabled };
    if (try self.cached(io, a, room_id, event_id)) |hit| return hit;
    if (self.getStatus() != .ready) return .{ .failed = .crypto_unavailable };
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    return self.decryptLocked(io, a, room_id, event_id, raw, false);
}

fn decryptLocked(self: *Crypto, io: std.Io, a: std.mem.Allocator, room_id: Text, event_id: Text, raw: matrix.sync.RawEvent, keep: bool) error{ Canceled, OutOfMemory }!Decrypted {
    if (self.engine == null) return .{ .failed = .crypto_unavailable };
    const result = self.engine.?.client.decryptRoomEvent(io, a, room_id, raw) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.CryptoError => .{ .failed = .undecryptable },
        error.StoreError, error.RuntimeError => .{ .failed = .crypto_unavailable },
        else => .{ .failed = .invalid },
    };
    if (keep) {
        const cached_json = std.json.Stringify.valueAlloc(a, result.doc.value, .{}) catch result.json;
        self.remember(io, room_id, event_id, cached_json) catch {};
    }
    return .{ .event = .{ .value = result.event, .trust = trustOf(result.encryption_info) } };
}

fn trustOf(info: std.json.Value) Trust {
    return switch (mc.verification.SenderTrust.fromEncryptionInfo(info)) {
        .unknown => .unknown_device,
        inline else => |trust| @field(Trust, @tagName(trust)),
    };
}

fn cacheKey(a: std.mem.Allocator, room_id: Text, event_id: Text) ![]u8 {
    return std.mem.concat(a, u8, &.{ room_id, "\x00", event_id });
}

fn cached(self: *Crypto, io: std.Io, a: std.mem.Allocator, room_id: Text, event_id: Text) !?Decrypted {
    const key = try cacheKey(a, room_id, event_id);
    const json = blk: {
        try self.cache_mutex.lock(io);
        defer self.cache_mutex.unlock(io);
        break :blk try a.dupe(u8, self.cache.get(key) orelse return null);
    };
    const doc = matrix.parseJson(a, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return .{ .event = .{
        .value = Inbox.field(doc.value, "event") orelse return null,
        .trust = trustOf(Inbox.field(doc.value, "encryption_info") orelse return null),
    } };
}

fn remember(self: *Crypto, io: std.Io, room_id: Text, event_id: Text, json: Text) !void {
    const zeroing = session_mod.zeroing_gpa;
    try self.cache_mutex.lock(io);
    defer self.cache_mutex.unlock(io);
    // ponytail: starts over when full. Use an LRU list if long timelines decrypt too often.
    if (self.cache_bytes + json.len > max_cache_bytes) self.clearCacheLocked();
    const key = try cacheKey(zeroing, room_id, event_id);
    errdefer zeroing.free(key);
    const copy = try zeroing.dupe(u8, json);
    errdefer zeroing.free(copy);
    const slot = try self.cache.getOrPut(zeroing, key);
    if (slot.found_existing) {
        zeroing.free(key);
        self.cache_bytes -= slot.value_ptr.len;
        zeroing.free(slot.value_ptr.*);
    }
    slot.value_ptr.* = copy;
    self.cache_bytes += copy.len;
}

fn clearCache(self: *Crypto, io: std.Io) void {
    self.cache_mutex.lockUncancelable(io);
    defer self.cache_mutex.unlock(io);
    self.clearCacheLocked();
}

fn clearCacheLocked(self: *Crypto) void {
    var it = self.cache.iterator();
    while (it.next()) |entry| {
        session_mod.zeroing_gpa.free(entry.key_ptr.*);
        session_mod.zeroing_gpa.free(entry.value_ptr.*);
    }
    self.cache.clearRetainingCapacity();
    self.cache_bytes = 0;
}

/// Whether a work step should call `flush`. A failed flush waits before the next attempt.
pub fn wantsFlush(self: *const Crypto, io: std.Io) bool {
    const needs_work = self.flush_needed or self.dirty_tracked_users_pending.load(.acquire) or self.device_lists_stale.load(.acquire);
    if (!enabled or !needs_work or self.getStatus() != .ready) return false;
    const at = self.flush_retry_ms_at.load(.acquire);
    if (at == 0) return true;
    return std.Io.Timestamp.now(io, .awake).toMilliseconds() >= at;
}

/// Uploads keys, queries devices and sends verification and backup requests.
/// A failure keeps the requests for the next call.
pub fn flush(self: *Crypto, io: std.Io, http: *matrix.HttpClient, session: *const Session) error{Canceled}!?Failure {
    if (!enabled or self.getStatus() != .ready) return null;
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    const failure = self.flushLocked(io, http, session) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => Failure.fromError(err),
    };
    self.flush_needed = failure != null or self.device_lists_stale.load(.acquire);
    self.flush_retry_ms_at.store(if (failure) |reason| std.Io.Timestamp.now(io, .awake).addDuration(
        .fromMilliseconds(@intCast(@min(@max(reason.retry_after_ms orelse 0, flush_retry_ms), std.time.ms_per_day))),
    ).toMilliseconds() else 0, .release);
    return failure;
}

fn flushLocked(self: *Crypto, io: std.Io, http: *matrix.HttpClient, session: *const Session) !?Failure {
    const client = &self.engine.?.client;
    if (self.dirty_tracked_users_pending.load(.acquire)) {
        try client.markAllTrackedUsersAsDirty(io);
        self.dirty_tracked_users_pending.store(false, .release);
    }
    var outcome = try client.flushOutgoingRequests(io, gpa, http, session, .{});
    defer outcome.deinit(gpa);
    switch (outcome) {
        .flushed => |count| {
            self.device_lists_stale.store(false, .release);
            if (count != 0) self.clearCache(io);
            return null;
        },
        .failed => |failure| {
            if (failure.kind == .keys_backup and isBackupGone(failure.reason)) {
                try client.disableBackup(io);
                self.backup_replaced = true;
                return null;
            }
            return .from(failure.reason, io);
        },
    }
}

fn isBackupGone(reason: anytype) bool {
    if (reason != .http or reason.http != .matrix_error) return false;
    const code = reason.http.matrix_error.value.errcode;
    return std.mem.eql(u8, code, "M_WRONG_ROOM_KEYS_VERSION") or std.mem.eql(u8, code, "M_NOT_FOUND");
}

pub const SendResult = union(enum) {
    /// Owned event ID, allocated with `c_allocator`.
    sent: []u8,
    /// `retryable` without `retry_after_ms` means that waiting does not help: keep the message and
    /// wait for the user.
    failed: Failure,
    /// The store is not open. The message must wait and must not be sent in plaintext.
    unavailable,
};

/// Encrypts and sends a pending outbox entry.
pub fn sendEntry(self: *Crypto, io: std.Io, http: *matrix.HttpClient, session: *const Session, entry: matrix.Outbox.Entry) !SendResult {
    if (!enabled or self.getStatus() != .ready or self.device_lists_stale.load(.acquire)) return .unavailable;
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    return sendResult(io, try mc.Outbox.sendEntry(&self.engine.?.client, io, gpa, http, session, entry, .{}));
}

/// Encrypts and sends one event of any type. `content_json` carries its relation, if any.
pub fn sendEvent(self: *Crypto, io: std.Io, http: *matrix.HttpClient, session: *const Session, room_id: Text, transaction_id: Text, event_type: Text, content_json: Text) !SendResult {
    if (!enabled or self.getStatus() != .ready or self.device_lists_stale.load(.acquire)) return .unavailable;
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    return sendResult(io, try self.engine.?.client.sendEncryptedEvent(io, gpa, http, session, .{ .room_id = room_id, .transaction_id = transaction_id, .event_type = event_type, .content_json = content_json }, .{}));
}

/// Encrypts and sends the event of an uploaded file.
pub fn sendMedia(self: *Crypto, io: std.Io, http: *matrix.HttpClient, session: *const Session, room_id: Text, transaction_id: Text, content: matrix.media_events.MediaContent) !SendResult {
    if (!enabled or self.getStatus() != .ready or self.device_lists_stale.load(.acquire)) return .unavailable;
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    return sendResult(io, try self.engine.?.client.sendEncryptedMedia(io, gpa, http, session, .{ .room_id = room_id, .transaction_id = transaction_id, .content = content }, .{}));
}

fn sendResult(io: std.Io, sent: anytype) SendResult {
    var outcome = sent;
    switch (outcome) {
        .sent => |message| return .{ .sent = message.event_id },
        .failed => |reason| {
            defer outcome.deinit(gpa);
            var failure: Failure = .from(reason, io);
            failure.retryable = mc.Outbox.classifyFailure(reason) == .retryable;
            failure.retry_after_ms = retryDelay(mc.Outbox, reason, io);
            return .{ .failed = failure };
        },
    }
}

/// Waiting time before one more attempt. Null if waiting does not help.
pub fn retryDelay(comptime Outbox: type, reason: anytype, io: std.Io) ?u64 {
    var random: u64 = undefined;
    io.random(std.mem.asBytes(&random));
    // Reports even long server delays, because the user decides when to retry.
    const policy: matrix.RetryPolicy = .{ .max_retries = 1, .max_server_delay_ms = std.math.maxInt(u32) };
    return Outbox.retryDelayMs(reason, policy, 0, std.Io.Clock.real.now(io).toMilliseconds(), random);
}

pub const RunContext = struct {
    io: std.Io,
    /// Arena of the action.
    a: std.mem.Allocator,
    /// Null while offline, when only `Action.Request.isLocal` requests run.
    http: ?*matrix.HttpClient,
    session: *const Session,
    rooms: *const matrix.SyncStore,
};

/// Runs a crypto request. Other requests must not get here.
pub fn run(self: *Crypto, ctx: RunContext, request: Action.Request) error{Canceled}!Action.Outcome {
    switch (self.getStatus()) {
        .disabled => return refuse(.crypto_disabled),
        .ready => {},
        else => return refuse(.crypto_unavailable),
    }
    if (!enabled) unreachable;
    try self.mutex.lock(ctx.io);
    defer self.mutex.unlock(ctx.io);
    return self.runLocked(ctx, request) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.InvalidState => refuse(.invalid_state),
        error.InvalidArgument, error.InvalidUtf8 => refuse(.invalid_request),
        else => .{ .failed = .fromError(err) },
    };
}

fn writeFailure(err: anyerror) error{Canceled}!Action.Outcome {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.PathAlreadyExists => refuse(.file_exists),
        else => refuse(.file),
    };
}

fn refuse(kind: Failure.Kind) Action.Outcome {
    return .{ .failed = .{ .kind = kind, .retryable = kind == .crypto_unavailable } };
}

fn runLocked(self: *Crypto, ctx: RunContext, request: Action.Request) !Action.Outcome {
    const io = ctx.io;
    const a = ctx.a;
    const client = &self.engine.?.client;
    const session = ctx.session;
    switch (request) {
        .cross_signing_status => return .{ .cross_signing = try client.crossSigningStatus(io) },
        .user_identity => |r| if (!r.fetch) return .{ .identity = (try client.userIdentity(io, a, r.user_id)).value },
        .user_devices => |r| return .{ .devices = (try client.userDevices(io, a, r.user_id)).value },
        // The payload is a secret, and the arena of the action wipes it.
        .verification_qr => |r| return .{ .qr_payload = (try client.verificationQrCode(io, a, r.user_id, r.flow_id)).payload },
        // Secrets too.
        .export_secrets => {
            const machine = self.engine.?.machine;
            const version = (try client.backupStatus(io, a)).value.version;
            const backup_key = if (version != null) try machine.exportSecret(a, .backup_key) else null;
            return .{ .login_secrets = .{
                .master_key = try machine.exportSecret(a, .master) orelse return refuse(.invalid_state),
                .self_signing_key = try machine.exportSecret(a, .self_signing) orelse return refuse(.invalid_state),
                .user_signing_key = try machine.exportSecret(a, .user_signing) orelse return refuse(.invalid_state),
                .backup = if (backup_key) |key| .{ .algorithm = backup_algorithm, .key = key, .version = version.? } else null,
            } };
        },
        .disable_backup => {
            try client.disableBackup(io);
            return .done;
        },
        .export_room_keys => |r| {
            const file = try client.exportRoomKeys(io, a, r.room_id, r.passphrase, mc.backup.default_export_rounds);
            Media.writeFile(io, r.path, file) catch |err| return writeFailure(err);
            return .done;
        },
        .save_recovery_key => |r| {
            const line = try std.mem.concat(a, u8, &.{ r.recovery_key, "\n" });
            Media.writeFile(io, r.path, line) catch |err| return writeFailure(err);
            return .done;
        },
        .import_room_keys => |r| {
            const file = std.Io.Dir.cwd().readFileAlloc(io, r.path, a, .limited(max_key_file_bytes)) catch |err|
                return if (err == error.Canceled) error.Canceled else refuse(.file);
            return .{ .imported = client.importRoomKeys(io, file, r.passphrase) catch |err| switch (err) {
                error.CryptoError => return refuse(.wrong_recovery_key),
                else => return err,
            } };
        },
        else => {},
    }
    const http = ctx.http orelse return refuse(.offline);
    switch (request) {
        // Only the fetching form gets here.
        .user_identity => |r| {
            const users = try std.json.Stringify.valueAlloc(a, &[_]Text{r.user_id}, .{});
            const machine = self.engine.?.machine;
            // Tracked, so that sync reports later changes.
            try machine.updateTrackedUsers(users);
            try client.queueRequests(io, try machine.queryKeys(a, users));
            const sent = try self.sendQueued(io, http, session);
            if (sent != .done) return sent;
            return .{ .identity = (try client.userIdentity(io, a, r.user_id)).value };
        },
        .set_device_trust => |r| {
            defer self.clearCache(io);
            try client.setDeviceTrust(io, r.user_id, r.device_id, r.trust);
            return self.sendQueued(io, http, session);
        },
        .set_user_trust => |r| {
            defer self.clearCache(io);
            try client.setUserTrust(io, r.user_id, r.trust);
            return self.sendQueued(io, http, session);
        },
        .request_verification => |r| {
            const flow_id = try client.requestVerification(io, a, r.user_id, r.device_id);
            try self.track(r.user_id, flow_id);
            const outcome = try self.sendQueued(io, http, session);
            return if (outcome == .done) .{ .verification = .{ .flow_id = flow_id } } else outcome;
        },
        .request_room_verification => |r| {
            const transaction_id = matrix.send.newTransactionId(io);
            switch (try client.sendRoomVerificationRequest(io, a, http, session, .{ .user_id = r.user_id, .room_id = r.room_id, .transaction_id = &transaction_id }, .{})) {
                .sent => |sent| {
                    try self.track(r.user_id, sent.event_id);
                    return .{ .verification = .{ .flow_id = sent.event_id } };
                },
                .failed => |reason| return .{ .failed = .from(reason, io) },
            }
        },
        .verification_action => |r| {
            defer self.clearCache(io);
            try client.verificationAction(io, r.user_id, r.flow_id, r.action);
            return self.sendQueued(io, http, session);
        },
        .scan_verification_qr => |r| {
            defer self.clearCache(io);
            const result = try client.scanVerificationQrCode(io, r.user_id, r.flow_id, r.payload);
            // Tells the other side in both cases.
            const sent = try self.sendQueued(io, http, session);
            if (sent != .done) return sent;
            return if (result == .accepted) .done else refuse(.key_mismatch);
        },
        .bootstrap_cross_signing => |r| return self.bootstrap(ctx, http, r),
        .backup_status => {
            const status = (try client.backupStatus(io, a)).value;
            var out: BackupStatus = .{ .version = status.version, .total = status.total, .backed_up = status.backed_up };
            switch (try client.serverBackup(io, a, http, session, .{})) {
                .found => |found| out.server_version = found.version.fields().version,
                .no_backup => {},
                .failed => |reason| return .{ .failed = .from(reason, io) },
            }
            // Keys sent to the old version would be lost.
            if (out.version) |version| if (out.server_version == null or !std.mem.eql(u8, version, out.server_version.?)) {
                try client.disableBackup(io);
                self.backup_replaced = true;
                out.version = null;
                out.backed_up = 0;
            };
            out.replaced = self.backup_replaced;
            if (out.version != null) switch (try isBackupRecoverable(http, a, session)) {
                .known => |known| out.recoverable = known and self.unfinished == null,
                .failed => |reason| return .{ .failed = .from(reason, io) },
            };
            return .{ .backup = out };
        },
        .enable_backup => |r| return self.enableBackup(ctx, http, r),
        .back_up_room_keys => switch (client.backUpRoomKeys(io, a, http, session, .{}) catch |err| switch (err) {
            error.InvalidState => return .no_backup,
            else => return err,
        }) {
            .complete => return .done,
            .failed => |reason| return .{ .failed = .from(reason, io) },
        },
        .recover => |r| return self.recover(ctx, http, r.recovery_key),
        .import_secrets => |r| return self.importSecrets(ctx, http, r),
        else => unreachable,
    }
}

fn sendQueued(self: *Crypto, io: std.Io, http: *matrix.HttpClient, session: *const Session) !Action.Outcome {
    var outcome = try self.engine.?.client.sendQueuedRequests(io, gpa, http, session, .{});
    defer outcome.deinit(gpa);
    return switch (outcome) {
        .flushed => .done,
        .failed => |failure| .{ .failed = .from(failure.reason, io) },
    };
}

fn bootstrap(self: *Crypto, ctx: RunContext, http: *matrix.HttpClient, request: Bootstrap) !Action.Outcome {
    const client = &self.engine.?.client;
    defer self.clearCache(ctx.io);
    var auth: ?matrix.uia.UiaAuth = null;
    while (true) switch (try client.bootstrapCrossSigning(ctx.io, ctx.a, http, ctx.session, .{ .reset = request.reset, .auth = auth })) {
        .uploaded => return .done,
        .failed => |reason| return .{ .failed = .from(reason.reason, ctx.io) },
        .uia_required => |challenge| {
            const supported = for (challenge.flows) |flow| {
                if (flow.stages.len == 1 and std.mem.eql(u8, flow.stages[0], "m.login.password")) break true;
            } else false;
            if (!supported) return .unsupported_uia;
            const password = request.password orelse return .{ .password_required = .{ .wrong_password = false } };
            if (auth != null) return .{ .password_required = .{ .wrong_password = true } };
            auth = .{ .password = .{ .user = ctx.session.user_id, .password = password, .session = challenge.session } };
        },
    };
}

/// Whether the default key of the secret storage encrypts a backup key. It can be the key of an older
/// backup, or a default key whose confirmation got lost: `unfinished` knows about those.
fn isBackupRecoverable(http: *matrix.HttpClient, a: std.mem.Allocator, session: *const matrix.auth.Session) !union(enum) { known: bool, failed: @FieldType(matrix.account_data.GetOutcome, "failed") } {
    var contents: [2]std.json.Value = undefined;
    for (&contents, [_]Text{ "m.secret_storage.default_key", "m.megolm_backup.v1" }) |*content, kind| {
        switch (try matrix.account_data.get(http, a, session, kind, .{})) {
            .content => |bytes| content.* = (matrix.parseJson(a, bytes) catch return .{ .known = false }).value,
            .not_found => return .{ .known = false },
            .failed => |reason| return .{ .failed = reason },
        }
    }
    const key_id = Inbox.string(contents[0], "key") orelse return .{ .known = false };
    const encrypted = Inbox.field(contents[1], "encrypted") orelse return .{ .known = false };
    return .{ .known = Inbox.field(encrypted, key_id) != null };
}

/// The default key of the secret storage, null if there is none.
fn defaultKey(io: std.Io, http: *matrix.HttpClient, a: std.mem.Allocator, session: *const matrix.auth.Session) !union(enum) { id: ?Text, failed: Action.Failure } {
    return switch (try matrix.account_data.get(http, a, session, "m.secret_storage.default_key", .{})) {
        .content => |content| .{ .id = Inbox.string((matrix.parseJson(a, content) catch return .{ .failed = .{ .kind = .invalid_response } }).value, "key") },
        .not_found => .{ .id = null },
        .failed => |reason| .{ .failed = .from(reason, io) },
    };
}

fn enableBackup(self: *Crypto, ctx: RunContext, http: *matrix.HttpClient, request: EnableBackup) !Action.Outcome {
    const io = ctx.io;
    const a = ctx.a;
    const session = ctx.session;
    const client = &self.engine.?.client;

    const current = (try client.backupStatus(io, a)).value.version;
    if (self.unfinished) |*old| if (request.recovery_key == null and !request.replace) {
        const live = switch (try client.serverBackup(io, a, http, session, .{})) {
            .found => |found| found.version.fields().version,
            .no_backup => "",
            .failed => |reason| return .{ .failed = .from(reason, io) },
        };
        const stored = switch (try defaultKey(io, http, a, session)) {
            .id => |id| id orelse old.key.key_id,
            .failed => |failure| return .{ .failed = failure },
        };
        // What was confirmed holds only while the backup and the recovery key are still the same ones.
        const same_key = std.mem.eql(u8, stored, old.key.key_id) or std.mem.eql(u8, stored, old.replaced_key orelse "");
        if (same_key and std.mem.eql(u8, old.version, current orelse "") and std.mem.eql(u8, old.version, live)) return self.finishBackup(ctx, http);
        self.dropUnfinished();
    };

    // Checked before the backup exists, so that a refusal changes nothing on the server.
    var key: ?mc.backup.RecoveryKey = null;
    if (request.recovery_key) |recovery_key| switch (try client.openSecretStorage(io, a, http, session, recovery_key, .{})) {
        .opened => |opened| key = opened,
        .no_secret_storage => return .no_secret_storage,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    const replaced_key = if (key != null) null else switch (try defaultKey(io, http, a, session)) {
        .id => |id| id,
        .failed => |failure| return .{ .failed = failure },
    };
    if (replaced_key != null and !request.replace) return .secret_storage_exists;

    const version = if (current != null and !request.replace) current.? else switch (try client.createBackup(io, a, http, session, .{ .replace = request.replace })) {
        .created => |version| version,
        .exists => return .backup_exists,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    self.backup_replaced = false;
    self.flush_needed = true;

    const z = session_mod.zeroing_gpa;
    const known = key != null;
    self.dropUnfinished();
    const kept = try z.dupe(u8, version);
    const kept_key = if (replaced_key) |id| z.dupe(u8, id) catch |err| {
        z.free(kept);
        return err;
    } else null;
    const own = (if (key) |opened| mc.backup.RecoveryKey.open(z, opened.recovery_key, opened.key_id, opened.content_json) else mc.backup.RecoveryKey.create(z)) catch |err| {
        z.free(kept);
        if (kept_key) |id| z.free(id);
        return err;
    };
    self.unfinished = .{ .version = kept, .key = own, .known = known, .replace = request.replace, .replaced_key = kept_key };
    return self.finishBackup(ctx, http);
}

/// Stores the key of `unfinished` on the server, again if the last try broke off.
fn finishBackup(self: *Crypto, ctx: RunContext, http: *matrix.HttpClient) !Action.Outcome {
    const work = &self.unfinished.?;
    switch (try self.engine.?.client.setUpSecretStorage(ctx.io, ctx.a, http, ctx.session, &work.key, .{ .replace = work.replace })) {
        .stored => {},
        .exists => return .secret_storage_exists,
        .failed => |reason| return .{ .failed = .from(reason, ctx.io) },
    }
    const out: Action.Outcome = .{ .backup_enabled = .{
        .version = try ctx.a.dupe(u8, work.version),
        .recovery_key = if (work.known) null else try ctx.a.dupe(u8, work.key.recovery_key),
    } };
    self.dropUnfinished();
    return out;
}

fn recover(self: *Crypto, ctx: RunContext, http: *matrix.HttpClient, recovery_key: Text) !Action.Outcome {
    const io = ctx.io;
    const a = ctx.a;
    const client = &self.engine.?.client;
    defer self.clearCache(io);
    const states = switch (try client.recover(io, a, http, ctx.session, recovery_key, .{})) {
        .recovered => |states| states,
        .no_secret_storage => return .no_secret_storage,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    const out: Recovered = .{ .backup = states.backup, .cross_signing = states.cross_signing, .keys = .{ .imported = 0, .total = 0, .failed = 0 } };
    return self.restoreKeys(ctx, http, out);
}

/// What `recover` does, with the keys themselves instead of the one that opens them on the server.
fn importSecrets(self: *Crypto, ctx: RunContext, http: *matrix.HttpClient, secrets: matrix.qr_login.Secrets) !Action.Outcome {
    const io = ctx.io;
    const a = ctx.a;
    const client = &self.engine.?.client;
    const machine = self.engine.?.machine;
    defer self.clearCache(io);
    // The server has to know the keys of this device before their signature, and this device the identity.
    const users = try std.json.Stringify.valueAlloc(a, &[_]Text{ctx.session.user_id}, .{});
    try machine.updateTrackedUsers(users);
    if (try self.flushLocked(io, http, ctx.session)) |failure| return .{ .failed = failure };
    try client.queueRequests(io, try machine.queryKeys(a, users));
    const queried = try self.sendQueued(io, http, ctx.session);
    if (queried != .done) return queried;

    var out: Recovered = .{ .backup = .missing, .cross_signing = .missing, .keys = .{ .imported = 0, .total = 0, .failed = 0 } };
    if (machine.importCrossSigning(.{ .master = secrets.master_key, .self_signing = secrets.self_signing_key, .user_signing = secrets.user_signing_key })) {
        const uploads = try machine.prepareCrossSigning(a, false);
        const signature = uploads.value.signature_upload orelse return refuse(.crypto);
        try client.queueRequests(io, try std.json.Stringify.valueAlloc(a, &.{signature}, .{}));
        const signed = try self.sendQueued(io, http, ctx.session);
        if (signed != .done) return signed;
        out.cross_signing = .recovered;
    } else |err| switch (err) {
        error.InvalidState, error.InvalidArgument => out.cross_signing = .mismatched,
        else => return err,
    }
    if (secrets.backup) |backup| switch (try client.serverBackup(io, a, http, ctx.session, .{})) {
        .found => |found| {
            const is_same = std.mem.eql(u8, backup.version, found.version.fields().version) and std.mem.eql(u8, backup.algorithm, backup_algorithm);
            out.backup = if (!is_same) .mismatched else if (machine.enableBackup(found.version.info_json, backup.version, backup.key)) .recovered else |err| switch (err) {
                error.InvalidState, error.InvalidArgument, error.InvalidJson => .mismatched,
                else => return err,
            };
        },
        .no_backup => {},
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    return self.restoreKeys(ctx, http, out);
}

/// Fetches the room keys if the backup is open.
fn restoreKeys(self: *Crypto, ctx: RunContext, http: *matrix.HttpClient, states: Recovered) !Action.Outcome {
    const io = ctx.io;
    const a = ctx.a;
    const client = &self.engine.?.client;
    var out = states;
    if (out.backup != .recovered) return .{ .recovered = out };
    self.backup_replaced = false;
    self.dropUnfinished();
    switch (try client.restoreRoomKeys(io, a, http, ctx.session, .{})) {
        .restored => |keys| out.keys = keys,
        .no_backup => {},
        .failed => |reason| {
            if (reason != .http or reason.http != .response_too_large) return .{ .failed = .from(reason, io) };
            for (ctx.rooms.rooms.keys(), ctx.rooms.rooms.values()) |room_id, *room| {
                if (!isEncrypted(room)) continue;
                switch (try client.restoreRoomKeys(io, a, http, ctx.session, .{ .room_id = room_id })) {
                    .restored => |keys| {
                        out.keys.imported += keys.imported;
                        out.keys.total += keys.total;
                        out.keys.failed += keys.failed;
                    },
                    .no_backup => {},
                    .failed => |room_reason| return .{ .failed = .from(room_reason, io) },
                }
            }
        },
    }
    return .{ .recovered = out };
}
