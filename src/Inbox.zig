const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Session = matrix.auth.Session;

pub const ms_per_day: u64 = 86_400_000;
pub const group_window_ms: u64 = 300_000;

pub const Delivery = enum { synced, pending, queued_offline, sent, failed };
pub const Room = struct {
    id: Text,
    title: Text,
    encrypted: bool = false,
    notification_count: u64 = 0,
    highlight_count: u64 = 0,
};
pub const Message = struct {
    sender: Text,
    body: Text,
    time: Text,
    timestamp_ms: ?u64 = null,
    position: ?i64 = null,
    delivery: Delivery = .synced,
    event_id: ?Text = null,
    transaction_id: ?Text = null,
};

pub fn utcDay(timestamp_ms: u64) u64 {
    return timestamp_ms / ms_per_day;
}

/// Formats a UTC day count since 1970-01-01 as `YYYY-MM-DD UTC` without external dependencies.
pub fn formatUtcDate(day: u64, buf: *[14]u8) Text {
    const safe_day = @min(day, 2_932_896); // 9999-12-31
    const z = safe_day + 719_468;
    const era = z / 146_097;
    const doe = z - era * 146_097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const year = if (m <= 2) y + 1 else y;
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} UTC", .{ year, m, d }) catch unreachable;
}

fn Snapshot(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator = .init(gpa),
        items: []const T = &.{},
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = .{};
        }
    };
}
const Rooms = Snapshot(Room);
const Messages = Snapshot(Message);

fn field(value: std.json.Value, key: Text) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn string(value: std.json.Value, key: Text) ?Text {
    const v = field(value, key) orelse return null;
    return if (v == .string and v.string.len != 0) v.string else null;
}

fn title(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, id: Text) !Text {
    for ([_]Text{ "m.room.name", "m.room.canonical_alias" }, [_]Text{ "name", "alias" }) |kind, key| {
        const raw = room.stateEvent(kind, "") orelse continue;
        var doc = matrix.parseJson(gpa, raw.bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer doc.deinit();
        const content = field(doc.value, "content") orelse continue;
        if (string(content, key)) |name| return a.dupe(u8, name);
    }
    return if (room.heroes.len > 0) a.dupe(u8, room.heroes[0]) else id;
}

fn messageFromValue(a: std.mem.Allocator, event: std.json.Value) !?Message {
    const kind = string(event, "type") orelse return null;
    const body = if (std.mem.eql(u8, kind, "m.room.encrypted")) "Encrypted message" else if (std.mem.eql(u8, kind, "m.room.message")) string(field(event, "content") orelse return null, "body") orelse return null else return null;
    const stamp = field(event, "origin_server_ts") orelse return null;
    // The SDK preserves JSON numbers as their original tokens.
    if (stamp != .number_string) return null;
    const millis = std.fmt.parseInt(u64, stamp.number_string, 10) catch return null;
    const minutes = millis / 60000;
    return .{
        .sender = try a.dupe(u8, string(event, "sender") orelse return null),
        .body = try a.dupe(u8, body),
        .time = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ minutes / 60 % 24, minutes % 60 }),
        .timestamp_ms = millis,
    };
}

fn message(a: std.mem.Allocator, raw: Text) !?Message {
    var doc = matrix.parseJson(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer doc.deinit();
    return messageFromValue(a, doc.value);
}

const DecodedEvent = struct {
    message: ?Message = null,
    txn_id: ?Text = null,
};

fn decodeTimelineEvent(a: std.mem.Allocator, raw: Text) !DecodedEvent {
    var doc = matrix.parseJson(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    defer doc.deinit();
    const txn_id = if (field(doc.value, "unsigned")) |u|
        if (string(u, "transaction_id")) |t| try a.dupe(u8, t) else null
    else
        null;
    return .{ .message = try messageFromValue(a, doc.value), .txn_id = txn_id };
}

fn unsignedTransactionId(a: std.mem.Allocator, raw: Text) !?Text {
    var doc = matrix.parseJson(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer doc.deinit();
    const unsigned = field(doc.value, "unsigned") orelse return null;
    const txn = string(unsigned, "transaction_id") orelse return null;
    return try a.dupe(u8, txn);
}

/// Immutable session identity for opening the SQLite cache without reading mutable tokens.
pub const CacheKey = struct {
    root: Text,
    base_url: Text,
    user_id: Text,
    device_id: Text,

    pub fn fromSession(root: Text, s: *const Session) error{NoDevice}!CacheKey {
        return .{
            .root = root,
            .base_url = s.base_url,
            .user_id = s.user_id,
            .device_id = s.device_id orelse return error.NoDevice,
        };
    }

    pub fn open(self: CacheKey, io: std.Io) !Store {
        if (!std.fs.path.isAbsolute(self.root)) return error.NoDataDir;
        const dir = try std.fs.path.join(gpa, &.{ self.root, "zatrix" });
        defer gpa.free(dir);
        const permissions: std.Io.Dir.Permissions = if (@hasDecl(std.Io.Dir.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
        const directory = try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{ .permissions = permissions, .open_options = .{ .follow_symlinks = false, .iterate = true } });
        defer directory.close(io);
        if (@hasDecl(std.Io.Dir.Permissions, "fromMode")) try directory.setPermissions(io, permissions);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_]Text{ self.base_url, self.user_id, self.device_id }) |part| {
            hash.update(part);
            hash.update(&.{0});
        }
        const file = std.fmt.bytesToHex(hash.finalResult(), .lower) ++ ".sqlite";
        const path = try std.fs.path.join(gpa, &.{ dir, file });
        defer gpa.free(path);
        return Store.open(io, gpa, path, .{ .user_id = self.user_id, .device_id = self.device_id });
    }
};

pub const Worker = struct {
    const SaveStatus = enum { unchanged, saved, failed };
    const FlagUpdate = enum { unchanged, set, clear };

    const OwnedCacheKey = struct {
        root: []u8,
        base_url: []u8,
        user_id: []u8,
        device_id: []u8,

        fn fromKey(key: CacheKey) !OwnedCacheKey {
            const root = try gpa.dupe(u8, key.root);
            errdefer gpa.free(root);
            const base_url = try gpa.dupe(u8, key.base_url);
            errdefer gpa.free(base_url);
            const user_id = try gpa.dupe(u8, key.user_id);
            errdefer gpa.free(user_id);
            const device_id = try gpa.dupe(u8, key.device_id);
            return .{ .root = root, .base_url = base_url, .user_id = user_id, .device_id = device_id };
        }

        fn asKey(self: *const OwnedCacheKey) CacheKey {
            return .{ .root = self.root, .base_url = self.base_url, .user_id = self.user_id, .device_id = self.device_id };
        }

        fn deinit(self: *OwnedCacheKey) void {
            gpa.free(self.root);
            gpa.free(self.base_url);
            gpa.free(self.user_id);
            gpa.free(self.device_id);
            self.* = undefined;
        }
    };

    pub const EnqueueStatus = enum { pending, acked, failed };

    pub const PendingCommand = union(enum) {
        enqueue: struct {
            request_id: u64,
            room_id: []u8,
            body: []u8,
            status: EnqueueStatus = .pending,
        },
        dismiss: []u8,

        fn deinit(self: *PendingCommand) void {
            switch (self.*) {
                .enqueue => |e| {
                    gpa.free(e.room_id);
                    gpa.free(e.body);
                },
                .dismiss => |txn| gpa.free(txn),
            }
            self.* = undefined;
        }
    };

    const SyncPollResult = union(enum) {
        updated: matrix.SyncClient.Update,
        failed: matrix.sync.Failure,
        canceled,
        transport_failed,

        fn deinit(self: *SyncPollResult) void {
            switch (self.*) {
                .updated => |*u| u.deinit(gpa),
                .failed => |*f| f.deinit(),
                .canceled, .transport_failed => {},
            }
            self.* = .canceled;
        }
    };

    const WorkResult = struct {
        kind: union(enum) {
            rooms: struct {
                snapshot: Rooms,
                synced: bool,
                verified: bool,
                outbox_changed: bool = false,
            },
            offline: struct {
                outbox_changed: bool = false,
            },
            storage_failed,
            session_invalid: Text,
            retry_sync,
        },
        save_status: SaveStatus = .unchanged,
        outbox_dirty_update: FlagUpdate = .unchanged,
        reconcile_needed_update: FlagUpdate = .unchanged,
        completed_commands: std.ArrayList(PendingCommand) = .empty,

        fn deinit(self: *WorkResult) void {
            if (self.kind == .rooms) self.kind.rooms.snapshot.deinit();
            freeCommandList(&self.completed_commands);
            self.* = .{ .kind = .storage_failed };
        }
    };

    const ActiveJob = union(enum) {
        none,
        work: struct {
            future: std.Io.Future(WorkResult),
            local_only: bool,
        },
        sync_poll: std.Io.Future(SyncPollResult),
    };

    const WorkContext = struct {
        root: Text,
        session: *Session,
        store: SecretStore,
        remembered: bool,
        local_only: bool,
        cache_only: bool,
        need_verify: bool,
        retry_token_save: bool,
        reconcile_needed: bool,
        sync_retried_after_refresh: bool = false,
        commands: std.ArrayList(PendingCommand) = .empty,
        sync_update: ?matrix.SyncClient.Update = null,
        sync_failure: ?matrix.sync.Failure = null,
    };

    http: ?matrix.HttpClient = null,
    client: ?matrix.SyncClient = null,
    last_key: ?OwnedCacheKey = null,
    done: std.atomic.Value(bool) = .init(false),
    active_job: ActiveJob = .none,
    commands: std.ArrayList(PendingCommand) = .empty,
    next_request_id: u64 = 1,
    completed_commands: std.ArrayList(PendingCommand) = .empty,
    pending_sync_update: ?matrix.SyncClient.Update = null,
    pending_sync_failure: ?matrix.sync.Failure = null,
    sync_retried_after_refresh: bool = false,
    reconcile_needed: bool = true,
    // Single-owner (UI thread only): updated solely in `retry()` and `applyWorkResult()`.
    outbox_dirty: bool = true,
    retry_requested: bool = false,
    rooms: Rooms = .{},
    ready: bool = false,
    loaded: bool = false,
    offline: bool = false,
    storage_failed: bool = false,
    verified: bool = true,
    invalid_reason: ?Text = null,
    save_warning: bool = false,
    pending_token_save: bool = false,
    token_expires_at: ?std.Io.Timestamp = null,
    deadline_initialized: bool = false,

    pub fn hasFailed(self: *const Worker) bool {
        return self.offline or self.storage_failed or self.invalid_reason != null;
    }

    pub fn hasPendingCommands(self: *const Worker) bool {
        return self.commands.items.len > 0 or self.pending_sync_update != null or self.pending_sync_failure != null;
    }

    pub fn takeCompletedCommands(self: *Worker) std.ArrayList(PendingCommand) {
        const out = self.completed_commands;
        self.completed_commands = .empty;
        return out;
    }

    pub fn isBusy(self: *const Worker) bool {
        return self.active_job != .none;
    }

    pub fn isSyncWaiting(self: *const Worker) bool {
        return self.active_job == .sync_poll;
    }

    pub fn startOffline(self: *Worker) void {
        self.offline = true;
        self.verified = false;
    }

    pub fn retry(self: *Worker) void {
        self.offline = false;
        self.storage_failed = false;
        self.outbox_dirty = true;
        self.sync_retried_after_refresh = false;
        if (self.active_job != .none) self.retry_requested = true;
    }

    fn enqueueTextAlloc(self: *Worker, room_id: Text, body: Text) !u64 {
        if (self.storage_failed) return error.StorageFailed;
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) return error.InvalidMessage;
        if (!matrix.send.isValid(.{ .room_id = room_id, .transaction_id = "0", .body = body })) return error.InvalidMessage;
        const room_copy = try gpa.dupe(u8, room_id);
        errdefer gpa.free(room_copy);
        const body_copy = try gpa.dupe(u8, body);
        errdefer gpa.free(body_copy);
        const request_id = self.next_request_id;
        try self.commands.append(gpa, .{ .enqueue = .{
            .request_id = request_id,
            .room_id = room_copy,
            .body = body_copy,
        } });
        self.next_request_id += 1;
        return request_id;
    }

    /// Queues an outgoing text message to be persisted and sent off the UI thread.
    /// Returns a request ID acknowledged in `acked_enqueues` or `failed_enqueues` after SQLite runs.
    pub fn enqueueText(self: *Worker, room_id: Text, body: Text) ?u64 {
        return self.enqueueTextAlloc(room_id, body) catch null;
    }

    fn dismissOutboxAlloc(self: *Worker, transaction_id: Text) !void {
        if (self.storage_failed or transaction_id.len == 0) return error.InvalidMessage;
        const txn_copy = try gpa.dupe(u8, transaction_id);
        errdefer gpa.free(txn_copy);
        try self.commands.append(gpa, .{ .dismiss = txn_copy });
    }

    /// Queues deletion of a failed or obsolete outbox entry off the UI thread.
    pub fn dismissOutbox(self: *Worker, transaction_id: Text) bool {
        self.dismissOutboxAlloc(transaction_id) catch return false;
        return true;
    }

    fn snapshotRooms(sync_client: *const matrix.SyncClient) !Rooms {
        var result: Rooms = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();
        var list: std.ArrayList(Room) = .empty;
        var iter = sync_client.store.rooms.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.membership != .join) continue;
            const id = try a.dupe(u8, entry.key_ptr.*);
            const encrypted = entry.value_ptr.stateEvent("m.room.encryption", "") != null;
            try list.append(a, .{
                .id = id,
                .title = try title(a, entry.value_ptr, id),
                .encrypted = encrypted,
                .notification_count = entry.value_ptr.notification_count,
                .highlight_count = entry.value_ptr.highlight_count,
            });
        }
        std.mem.sort(Room, list.items, {}, struct {
            fn less(_: void, x: Room, y: Room) bool {
                return std.ascii.lessThanIgnoreCase(x.title, y.title);
            }
        }.less);
        result.items = list.items;
        return result;
    }

    fn dropClient(self: *Worker) void {
        if (self.client) |*client| client.deinit();
        self.client = null;
    }

    fn invalidate(self: *Worker, io: std.Io, ctx: *const WorkContext, reason: Text, save_status: SaveStatus) WorkResult {
        self.dropClient();
        if (ctx.remembered) ctx.store.clear(io) catch {};
        return .{ .kind = .{ .session_invalid = reason }, .save_status = save_status };
    }

    const ApplyOutcome = struct {
        changed: bool = false,
        storage_failed: bool = false,
    };

    fn markAllCommandsFailed(commands: []PendingCommand) void {
        for (commands) |*cmd| {
            if (cmd.* == .enqueue) cmd.enqueue.status = .failed;
        }
    }

    fn applyCommands(io: std.Io, db: *Store, commands: []PendingCommand) ApplyOutcome {
        var changed = false;
        var storage_failed = false;

        for (commands, 0..) |*cmd, idx| {
            switch (cmd.*) {
                .enqueue => |*e| {
                    const txn_id = matrix.send.newTransactionId(io);
                    _ = db.enqueueOutbox(.{
                        .room_id = e.room_id,
                        .transaction_id = &txn_id,
                        .body = e.body,
                    }) catch |err| switch (err) {
                        error.DuplicateTransactionId, error.InvalidMessage => {
                            e.status = .failed;
                            continue;
                        },
                        else => {
                            storage_failed = true;
                            markAllCommandsFailed(commands[idx..]);
                            break;
                        },
                    };
                    e.status = .acked;
                    changed = true;
                },
                .dismiss => |txn| {
                    const deleted = db.deleteOutbox(txn) catch {
                        storage_failed = true;
                        markAllCommandsFailed(commands[idx + 1 ..]);
                        break;
                    };
                    if (deleted) changed = true;
                },
            }
        }
        return .{
            .changed = changed,
            .storage_failed = storage_failed,
        };
    }

    fn reconcileOutboxForRoom(io: std.Io, db: *Store, room_id: Text, entries: []const matrix.Outbox.Entry) !bool {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var seen_events: std.StringHashMapUnmanaged(void) = .empty;
        var seen_txns: std.StringHashMapUnmanaged(void) = .empty;
        var before: ?i64 = null;
        while (true) {
            try io.checkCancel();
            var rows = try db.timeline(gpa, room_id, before, 50);
            defer rows.deinit();
            for (rows.items) |row| {
                before = row.position;
                try seen_events.put(a, try a.dupe(u8, row.event_id), {});
                if (try unsignedTransactionId(a, row.event.bytes)) |txn| {
                    try seen_txns.put(a, txn, {});
                }
            }
            if (rows.items.len < 50) break;
        }
        var deleted = false;
        for (entries) |entry| {
            try io.checkCancel();
            if (!std.mem.eql(u8, entry.room_id, room_id)) continue;
            const matched_txn = seen_txns.contains(entry.transaction_id);
            const matched_event = if (entry.event_id) |eid| seen_events.contains(eid) else false;
            if (matched_txn or matched_event) {
                if (try db.deleteOutbox(entry.transaction_id)) deleted = true;
            }
        }
        return deleted;
    }

    fn reconcileAllOutbox(io: std.Io, db: *Store) !bool {
        var all = try db.outbox(gpa);
        defer all.deinit();
        if (all.items.len == 0) return false;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var checked: std.StringHashMapUnmanaged(void) = .empty;
        var deleted = false;
        for (all.items) |entry| {
            try io.checkCancel();
            if (checked.contains(entry.room_id)) continue;
            try checked.put(a, entry.room_id, {});
            if (try reconcileOutboxForRoom(io, db, entry.room_id, all.items)) deleted = true;
        }
        return deleted;
    }

    fn reconcileChangesOutbox(db: *Store, changes: matrix.SyncStore.Changes) !bool {
        var all = try db.outbox(gpa);
        defer all.deinit();
        if (all.items.len == 0) return false;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var seen_events: std.StringHashMapUnmanaged(void) = .empty;
        var seen_txns: std.StringHashMapUnmanaged(void) = .empty;
        var deleted = false;
        for (changes.rooms) |room_change| {
            var room_has_outbox = false;
            for (all.items) |entry| {
                if (std.mem.eql(u8, entry.room_id, room_change.room_id)) {
                    room_has_outbox = true;
                    break;
                }
            }
            if (!room_has_outbox) continue;
            seen_events.clearRetainingCapacity();
            seen_txns.clearRetainingCapacity();
            for (room_change.timeline) |ev| {
                try seen_events.put(a, ev.event_id, {});
                if (try unsignedTransactionId(a, ev.event.bytes)) |txn| {
                    try seen_txns.put(a, txn, {});
                }
            }
            for (all.items) |entry| {
                if (!std.mem.eql(u8, entry.room_id, room_change.room_id)) continue;
                const matched_txn = seen_txns.contains(entry.transaction_id);
                const matched_event = if (entry.event_id) |eid| seen_events.contains(eid) else false;
                if (matched_txn or matched_event) {
                    if (try db.deleteOutbox(entry.transaction_id)) deleted = true;
                }
            }
        }
        return deleted;
    }

    fn flushOutbox(self: *Worker, io: std.Io, db: *Store, ctx: *const WorkContext, save_status: *SaveStatus) ?WorkResult {
        var outbox_changed = false;
        var pending = db.pendingOutbox(gpa) catch return .{ .kind = .storage_failed, .save_status = save_status.* };
        defer pending.deinit();
        for (pending.items) |entry| {
            var retried_after_refresh = false;
            while (true) {
                var out = self.client.?.sendText(gpa, entry.textMessage(), .{}) catch {
                    self.dropClient();
                    return .{ .kind = .{ .offline = .{ .outbox_changed = outbox_changed } }, .save_status = save_status.* };
                };
                defer out.deinit(gpa);
                switch (out) {
                    .sent => |sent| {
                        db.markOutboxSent(entry.transaction_id, sent.event_id) catch |err| switch (err) {
                            error.UnknownTransactionId, error.InvalidTransition, error.InvalidEventId => {},
                            else => return .{ .kind = .storage_failed, .save_status = save_status.* },
                        };
                        outbox_changed = true;
                        break;
                    },
                    .failed => |reason| {
                        if (!retried_after_refresh and session_mod.canRefreshSendFailure(reason) and ctx.session.refresh_token != null) {
                            retried_after_refresh = true;
                            const refreshed = session_mod.refreshAndSave(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                                self.dropClient();
                                return .{ .kind = .{ .offline = .{ .outbox_changed = outbox_changed } }, .save_status = save_status.* };
                            };
                            switch (refreshed) {
                                .refreshed => |r| {
                                    save_status.* = if (r.save_failed) .failed else .saved;
                                    self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                                    continue;
                                },
                                .offline => {
                                    self.dropClient();
                                    return .{ .kind = .{ .offline = .{ .outbox_changed = outbox_changed } }, .save_status = save_status.* };
                                },
                                .invalid => return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status.*),
                            }
                        }
                        if (session_mod.isInvalidSessionSendFailure(reason)) {
                            return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status.*);
                        }
                        switch (matrix.Outbox.classifyFailure(reason)) {
                            .terminal => {
                                db.markOutboxFailed(entry.transaction_id) catch |err| switch (err) {
                                    error.UnknownTransactionId, error.InvalidTransition => {},
                                    else => return .{ .kind = .storage_failed, .save_status = save_status.* },
                                };
                                outbox_changed = true;
                                break;
                            },
                            .retryable => {
                                self.dropClient();
                                return .{ .kind = .{ .offline = .{ .outbox_changed = outbox_changed } }, .save_status = save_status.* };
                            },
                        }
                    },
                }
            }
        }
        if (!outbox_changed) return null;
        const rooms = snapshotRooms(&self.client.?) catch return .{ .kind = .storage_failed, .save_status = save_status.* };
        return .{
            .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = true, .outbox_changed = true } },
            .save_status = save_status.*,
            .outbox_dirty_update = .clear,
        };
    }

    fn workStep(self: *Worker, io: std.Io, ctx: *WorkContext) WorkResult {
        var save_status: SaveStatus = .unchanged;
        var outbox_dirty_update: FlagUpdate = .unchanged;
        var reconcile_needed_update: FlagUpdate = .unchanged;
        if (ctx.retry_token_save and ctx.remembered) {
            if (session_mod.save(ctx.store, io, gpa, ctx.session)) |_| {
                save_status = .saved;
            } else |_| {
                save_status = .failed;
            }
        }

        const key = CacheKey.fromSession(ctx.root, ctx.session) catch {
            // Drop any advanced in-memory sync client if an unsaved batch could not be committed.
            if (ctx.sync_update != null) self.dropClient();
            markAllCommandsFailed(ctx.commands.items);
            return .{ .kind = .storage_failed, .save_status = save_status };
        };
        var db = key.open(io) catch {
            if (ctx.sync_update != null) self.dropClient();
            markAllCommandsFailed(ctx.commands.items);
            return .{ .kind = .storage_failed, .save_status = save_status };
        };
        defer db.close();

        var outbox_changed = false;
        if (ctx.commands.items.len > 0) {
            const outcome = applyCommands(io, &db, ctx.commands.items);
            outbox_changed = outcome.changed;
            if (outcome.changed) outbox_dirty_update = .set;
            if (outcome.storage_failed) {
                if (ctx.sync_update != null) self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                };
            }
        }

        if (self.http == null) self.http = matrix.HttpClient.init(gpa, io);
        if (self.client == null) {
            const saved = db.load(gpa) catch {
                if (ctx.sync_update != null) self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                };
            };
            self.client = matrix.SyncClient.init(gpa, &self.http.?, ctx.session);
            self.client.?.store = saved;
            if (ctx.local_only or ctx.cache_only or !self.loaded) {
                const rooms = snapshotRooms(&self.client.?) catch {
                    if (ctx.sync_update != null) self.dropClient();
                    return .{
                        .kind = .storage_failed,
                        .save_status = save_status,
                        .outbox_dirty_update = outbox_dirty_update,
                        .reconcile_needed_update = reconcile_needed_update,
                    };
                };
                return .{
                    .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify, .outbox_changed = outbox_changed } },
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                    .reconcile_needed_update = reconcile_needed_update,
                };
            }
        }
        // Run full outbox recovery only in non-local work steps so `local_only` stays bounded
        // and `deinit()` cancels between pages via `io.checkCancel()`.
        if (!ctx.local_only and ctx.reconcile_needed and ctx.sync_update == null) {
            if (reconcileAllOutbox(io, &db)) |deleted| {
                if (deleted) outbox_changed = true;
                reconcile_needed_update = .clear;
            } else |_| {
                reconcile_needed_update = .set;
            }
        }

        if (ctx.sync_update) |*update| {
            db.save(gpa, update.changes) catch {
                self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                };
            };
            if (reconcileChangesOutbox(&db, update.changes)) |deleted| {
                if (deleted) outbox_changed = true;
            } else |_| {
                // Keep a recovery pass scheduled so a transient delete error cannot strand a stale echo.
                reconcile_needed_update = .set;
            }
            const rooms = snapshotRooms(&self.client.?) catch {
                self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                    .reconcile_needed_update = reconcile_needed_update,
                };
            };
            return .{
                .kind = .{ .rooms = .{ .snapshot = rooms, .synced = true, .verified = true, .outbox_changed = outbox_changed } },
                .save_status = save_status,
                .outbox_dirty_update = outbox_dirty_update,
                .reconcile_needed_update = reconcile_needed_update,
            };
        }

        if (ctx.local_only or ctx.cache_only or ctx.commands.items.len > 0) {
            const rooms = snapshotRooms(&self.client.?) catch return .{
                .kind = .storage_failed,
                .save_status = save_status,
                .outbox_dirty_update = outbox_dirty_update,
                .reconcile_needed_update = reconcile_needed_update,
            };
            return .{
                .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify, .outbox_changed = outbox_changed } },
                .save_status = save_status,
                .outbox_dirty_update = outbox_dirty_update,
                .reconcile_needed_update = reconcile_needed_update,
            };
        }

        if (ctx.sync_failure) |reason| {
            if (!ctx.sync_retried_after_refresh and session_mod.canRefreshAfter(reason) and ctx.session.refresh_token != null) {
                const refreshed = session_mod.refreshAndSave(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                    self.dropClient();
                    return .{ .kind = .{ .offline = .{} }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
                };
                switch (refreshed) {
                    .refreshed => |r| {
                        save_status = if (r.save_failed) .failed else .saved;
                        self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                        return .{ .kind = .retry_sync, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
                    },
                    .offline => {
                        self.dropClient();
                        return .{ .kind = .{ .offline = .{} }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
                    },
                    .invalid => return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status),
                }
            }
            if (session_mod.classifySyncFailure(reason) == .invalid_session) {
                return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status);
            }
            self.dropClient();
            return .{ .kind = .{ .offline = .{} }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
        }

        if (ctx.need_verify) {
            const verified = session_mod.verify(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                self.dropClient();
                return .{ .kind = .{ .offline = .{} }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
            };
            switch (verified) {
                .verified => |v| {
                    if (v.rotated) {
                        save_status = if (v.save_failed) .failed else .saved;
                        self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                    }
                },
                .offline => |o| {
                    if (o.rotated) {
                        save_status = if (o.save_failed) .failed else .saved;
                        self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                    }
                    self.dropClient();
                    return .{ .kind = .{ .offline = .{} }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
                },
                .invalid => |msg| return self.invalidate(io, ctx, msg, save_status),
            }
        }

        // Refresh is serialized inside the work phase so it never overlaps `SyncClient.next` or `sendText`.
        if (ctx.session.refresh_token != null and session_mod.shouldRefreshProactively(io, self.token_expires_at)) {
            const refreshed = session_mod.refreshAndSave(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                self.dropClient();
                return .{ .kind = .{ .offline = .{} }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
            };
            switch (refreshed) {
                .refreshed => |r| {
                    save_status = if (r.save_failed) .failed else .saved;
                    self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                },
                .offline => {
                    self.dropClient();
                    return .{ .kind = .{ .offline = .{} }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
                },
                .invalid => return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status),
            }
        }

        if (self.flushOutbox(io, &db, ctx, &save_status)) |res| {
            var owned = res;
            if (reconcile_needed_update != .unchanged) owned.reconcile_needed_update = reconcile_needed_update;
            return owned;
        }

        const rooms = snapshotRooms(&self.client.?) catch return .{
            .kind = .storage_failed,
            .save_status = save_status,
            .reconcile_needed_update = reconcile_needed_update,
        };
        return .{
            .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = true, .outbox_changed = outbox_changed } },
            .save_status = save_status,
            .outbox_dirty_update = .clear,
            .reconcile_needed_update = reconcile_needed_update,
        };
    }

    pub fn freeCommandList(commands: *std.ArrayList(PendingCommand)) void {
        for (commands.items) |*cmd| cmd.deinit();
        commands.deinit(gpa);
        commands.* = .empty;
    }

    fn runWork(self: *Worker, io: std.Io, ctx_in: WorkContext) WorkResult {
        var ctx = ctx_in;
        defer {
            if (ctx.sync_update) |*u| u.deinit(gpa);
            if (ctx.sync_failure) |*f| f.deinit();
            self.done.store(true, .release);
        }
        var result = self.workStep(io, &ctx);
        // Transfer the processed command list back with zero allocation so no receipt can be lost on OOM.
        result.completed_commands = ctx.commands;
        ctx.commands = .empty;
        return result;
    }

    /// Runs ONLY `SyncClient.next`. Isolated from SQLite, `sendText`, and `refreshAndSave` so
    /// cancelling an idle long-poll can never interrupt writes or token rotation.
    fn runSyncPoll(self: *Worker) SyncPollResult {
        defer self.done.store(true, .release);
        const out = self.client.?.next(.{}) catch |err| {
            return if (err == error.Canceled) .canceled else .transport_failed;
        };
        return switch (out) {
            .updated => |u| .{ .updated = u },
            .failed => |f| .{ .failed = f },
        };
    }

    fn applySaveStatus(self: *Worker, status: SaveStatus, remembered: bool) void {
        switch (status) {
            .saved => {
                self.save_warning = false;
                self.pending_token_save = false;
            },
            .failed => {
                self.save_warning = true;
                if (remembered) self.pending_token_save = true;
            },
            .unchanged => {},
        }
    }

    fn applyWorkResult(self: *Worker, result_in: WorkResult, remembered: bool) bool {
        var result = result_in;
        self.applySaveStatus(result.save_status, remembered);
        switch (result.reconcile_needed_update) {
            .set => self.reconcile_needed = true,
            .clear => self.reconcile_needed = false,
            .unchanged => {},
        }
        switch (result.outbox_dirty_update) {
            .set => self.outbox_dirty = true,
            .clear => if (!self.retry_requested) {
                self.outbox_dirty = false;
            },
            .unchanged => {},
        }
        self.retry_requested = false;
        if (result.completed_commands.items.len > 0) {
            if (self.completed_commands.items.len == 0) {
                self.completed_commands = result.completed_commands;
                result.completed_commands = .empty;
            } else {
                // Only hit if caller did not drain between steps; append then release source buffer.
                self.completed_commands.appendSlice(gpa, result.completed_commands.items) catch {
                    freeCommandList(&result.completed_commands);
                };
                if (result.completed_commands.items.len > 0) {
                    result.completed_commands.deinit(gpa);
                    result.completed_commands = .empty;
                }
            }
        }
        switch (result.kind) {
            .rooms => |r| {
                self.rooms.deinit();
                self.rooms = r.snapshot;
                self.loaded = true;
                self.verified = r.verified;
                if (r.synced) self.ready = true;
                return true;
            },
            .offline => |o| {
                const was_offline = self.offline;
                self.offline = true;
                self.ready = false;
                self.sync_retried_after_refresh = false;
                return !was_offline or o.outbox_changed;
            },
            .retry_sync => {
                self.sync_retried_after_refresh = true;
                return false;
            },
            .storage_failed => {
                self.storage_failed = true;
                self.loaded = false;
                self.ready = false;
                // Surface any commands queued while the failed batch was in flight back to the UI
                // as failed so their drafts are preserved and composers never lock.
                if (self.commands.items.len > 0) {
                    markAllCommandsFailed(self.commands.items);
                    if (self.completed_commands.items.len == 0) {
                        self.completed_commands = self.commands;
                        self.commands = .empty;
                    } else {
                        self.completed_commands.appendSlice(gpa, self.commands.items) catch {
                            freeCommandList(&self.commands);
                        };
                        if (self.commands.items.len > 0) {
                            self.commands.deinit(gpa);
                            self.commands = .empty;
                        }
                    }
                }
                return false;
            },
            .session_invalid => |reason| {
                self.invalid_reason = reason;
                self.ready = false;
                return false;
            },
        }
    }

    fn applySyncPollResult(self: *Worker, result: SyncPollResult, was_canceled: bool) bool {
        switch (result) {
            .updated => |u| {
                if (self.pending_sync_update) |*old| old.deinit(gpa);
                self.pending_sync_update = u;
                self.sync_retried_after_refresh = false;
                return false;
            },
            .failed => |f| {
                var owned = f;
                if (was_canceled) {
                    owned.deinit();
                    return false;
                }
                if (self.pending_sync_failure) |*old| old.deinit();
                self.pending_sync_failure = owned;
                return false;
            },
            .canceled => return false,
            .transport_failed => {
                if (was_canceled) return false;
                self.dropClient();
                const was_offline = self.offline;
                self.offline = true;
                self.ready = false;
                self.sync_retried_after_refresh = false;
                return !was_offline;
            },
        }
    }

    pub fn poll(self: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) bool {
        if (!self.deadline_initialized) {
            self.deadline_initialized = true;
            self.token_expires_at = session_mod.nextRefreshDeadline(io, s.expires_in_ms);
        }
        if (self.last_key == null) {
            if (CacheKey.fromSession(root, s)) |key| {
                self.last_key = OwnedCacheKey.fromKey(key) catch null;
            } else |_| {}
        }
        var changed = false;
        switch (self.active_job) {
            .none => {},
            .work => |*work| {
                if (!self.done.load(.acquire)) return false;
                const result = work.future.await(io);
                self.active_job = .none;
                if (self.applyWorkResult(result, remembered)) changed = true;
            },
            .sync_poll => |*job| {
                if (self.done.load(.acquire)) {
                    const result = job.await(io);
                    self.active_job = .none;
                    if (self.applySyncPollResult(result, false)) changed = true;
                } else if (self.commands.items.len > 0) {
                    // Only the pure `/sync` long-poll future can be cancelled by UI commands.
                    const result = job.cancel(io);
                    self.active_job = .none;
                    if (self.applySyncPollResult(result, true)) changed = true;
                } else {
                    return false;
                }
            },
        }
        if (self.invalid_reason != null or self.storage_failed) return changed;

        const need_local_work = self.commands.items.len > 0 or self.pending_sync_update != null or !self.loaded;
        if (need_local_work) {
            const moved_commands = self.commands;
            self.commands = .empty;
            const moved_update = self.pending_sync_update;
            self.pending_sync_update = null;
            self.done.store(false, .monotonic);
            const future = io.concurrent(runWork, .{ self, io, WorkContext{
                .root = root,
                .session = s,
                .store = store,
                .remembered = remembered,
                .local_only = true,
                .cache_only = self.offline,
                .need_verify = !self.verified,
                .retry_token_save = self.pending_token_save,
                .reconcile_needed = self.reconcile_needed,
                .commands = moved_commands,
                .sync_update = moved_update,
            } }) catch {
                // Restore moved state with zero allocation.
                self.commands = moved_commands;
                self.pending_sync_update = moved_update;
                self.offline = true;
                return changed;
            };
            self.active_job = .{ .work = .{ .future = future, .local_only = true } };
            return changed;
        }

        if (self.offline and self.loaded) return changed;

        const need_proactive_refresh = s.refresh_token != null and session_mod.shouldRefreshProactively(io, self.token_expires_at);
        // Do not include `reconcile_needed` here: if outbox cleanup fails persistently, `/sync`
        // must still advance between recovery attempts (which run on subsequent work steps or Retry).
        const need_online_work = self.pending_sync_failure != null or
            !self.verified or
            self.outbox_dirty or
            need_proactive_refresh or
            self.client == null;
        if (need_online_work) {
            const moved_failure = self.pending_sync_failure;
            self.pending_sync_failure = null;
            self.done.store(false, .monotonic);
            const future = io.concurrent(runWork, .{ self, io, WorkContext{
                .root = root,
                .session = s,
                .store = store,
                .remembered = remembered,
                .local_only = false,
                .cache_only = false,
                .need_verify = !self.verified,
                .retry_token_save = self.pending_token_save,
                .reconcile_needed = self.reconcile_needed,
                .sync_retried_after_refresh = self.sync_retried_after_refresh,
                .sync_failure = moved_failure,
            } }) catch {
                self.pending_sync_failure = moved_failure;
                self.offline = true;
                return changed;
            };
            self.active_job = .{ .work = .{ .future = future, .local_only = false } };
            return changed;
        }

        self.done.store(false, .monotonic);
        const future = io.concurrent(runSyncPoll, .{self}) catch {
            self.offline = true;
            return changed;
        };
        self.active_job = .{ .sync_poll = future };
        return changed;
    }

    fn drainCommandsOffUi(io: std.Io, key: CacheKey, commands: []PendingCommand) void {
        var db = key.open(io) catch return;
        defer db.close();
        _ = applyCommands(io, &db, commands);
    }

    pub fn deinit(self: *Worker, io: std.Io) void {
        switch (self.active_job) {
            .none => {},
            .sync_poll => |*job| {
                var result = job.cancel(io);
                result.deinit();
            },
            .work => |*work| {
                // Local-only work (SQLite enqueue/checkpoint/keyring) settles quickly without dropping writes.
                var result = if (work.local_only) work.future.await(io) else work.future.cancel(io);
                result.deinit();
            },
        }
        self.active_job = .none;
        // Drain any accepted commands off the UI thread before tearing down.
        if (self.commands.items.len > 0) {
            if (self.last_key) |*owned_key| {
                if (io.concurrent(drainCommandsOffUi, .{ io, owned_key.asKey(), self.commands.items })) |job_val| {
                    var job = job_val;
                    job.await(io);
                } else |_| {}
            }
        }
        if (self.last_key) |*k| k.deinit();
        if (self.pending_sync_update) |*u| u.deinit(gpa);
        if (self.pending_sync_failure) |*f| f.deinit();
        freeCommandList(&self.commands);
        freeCommandList(&self.completed_commands);
        self.dropClient();
        if (self.http) |*http| http.deinit();
        self.rooms.deinit();
        self.* = .{};
    }
};

pub const Reader = struct {
    pub const default_page_size: usize = 50;
    pub const page_step: usize = 50;
    pub const max_pinned_limit: usize = 4096;
    const max_batch_rows: u32 = 50;

    const ReadResult = struct {
        messages: Messages,
        has_older: bool,
        applied_limit: usize,
    };

    job: ?std.Io.Future(?ReadResult) = null,
    done: std.atomic.Value(bool) = .init(false),
    messages: Messages = .{},
    limit: usize = default_page_size,
    requested_limit: ?usize = null,
    pinned_min_pos: ?i64 = null,
    has_older: bool = false,
    loading_older: bool = false,
    failed: bool = false,
    dirty: bool = false,

    /// Expands the cached history window by one page without clearing currently displayed messages.
    /// Keeps `limit` unchanged until the expanded read succeeds so failures do not double-increment.
    pub fn loadOlder(self: *Reader) bool {
        if (self.loading_older or !self.has_older) return false;
        const next_limit = std.math.add(usize, self.limit, page_step) catch return false;
        self.requested_limit = next_limit;
        self.loading_older = true;
        self.dirty = true;
        return true;
    }

    pub fn setLimit(self: *Reader, limit: usize) void {
        self.limit = @max(default_page_size, limit);
        self.requested_limit = null;
    }

    /// Pins a minimum SQLite timeline position that live refreshes keep inside the loaded window
    /// so large incoming sync bursts cannot evict the messages the user is reading.
    pub fn setPinnedMinPos(self: *Reader, pos: ?i64) void {
        self.pinned_min_pos = pos;
    }

    fn effectiveLimit(self: *const Reader) usize {
        return self.requested_limit orelse self.limit;
    }

    fn read(io: std.Io, key: CacheKey, id: Text, offline: bool, limit: usize, pinned_min_pos: ?i64) !ReadResult {
        var db = try key.open(io);
        defer db.close();
        var result: Messages = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();

        // Read outbox BEFORE timeline so a concurrent `db.save` + outbox delete between queries
        // can at most return both copies (deduplicated below) and never hide a message briefly.
        var outbox_entries = try db.roomOutbox(gpa, id);
        defer outbox_entries.deinit();

        var list: std.ArrayList(Message) = .empty;
        var seen_events: std.StringHashMapUnmanaged(void) = .empty;
        var seen_txns: std.StringHashMapUnmanaged(void) = .empty;
        var before: ?i64 = null;
        var loaded_rows: usize = 0;
        var exhausted = false;
        while (true) {
            const need_limit = loaded_rows < limit;
            const need_pin = if (pinned_min_pos) |min_pos|
                loaded_rows < max_pinned_limit and (before == null or before.? > min_pos)
            else
                false;
            if (!need_limit and !need_pin) break;
            try io.checkCancel();
            const want: usize = if (need_limit) limit - loaded_rows else @min(max_batch_rows, max_pinned_limit - loaded_rows);
            const batch: u32 = @intCast(@min(want, max_batch_rows));
            if (batch == 0) break;
            var rows = try db.timeline(gpa, id, before, batch);
            defer rows.deinit();
            for (rows.items) |row| {
                before = row.position;
                const eid = try a.dupe(u8, row.event_id);
                try seen_events.put(a, eid, {});
                const decoded = try decodeTimelineEvent(a, row.event.bytes);
                if (decoded.txn_id) |txn| try seen_txns.put(a, txn, {});
                if (decoded.message) |m| {
                    var with_id = m;
                    with_id.position = row.position;
                    with_id.event_id = eid;
                    with_id.transaction_id = decoded.txn_id;
                    try list.append(a, with_id);
                }
            }
            loaded_rows += rows.items.len;
            if (rows.items.len < batch) {
                exhausted = true;
                break;
            }
        }
        var has_older = false;
        if (!exhausted and before != null) {
            try io.checkCancel();
            var probe = try db.timeline(gpa, id, before, 1);
            defer probe.deinit();
            has_older = probe.items.len > 0;
        }
        std.mem.reverse(Message, list.items);

        for (outbox_entries.items) |entry| {
            if (seen_txns.contains(entry.transaction_id)) continue;
            if (entry.event_id) |eid| if (seen_events.contains(eid)) continue;
            const delivery: Delivery = switch (entry.status) {
                .pending => if (offline) .queued_offline else .pending,
                .sent => .sent,
                .failed => .failed,
            };
            try list.append(a, .{
                .sender = try a.dupe(u8, key.user_id),
                .body = try a.dupe(u8, entry.body),
                .time = "",
                .timestamp_ms = null,
                .delivery = delivery,
                .transaction_id = try a.dupe(u8, entry.transaction_id),
            });
        }
        result.items = list.items;
        return .{ .messages = result, .has_older = has_older, .applied_limit = @max(limit, loaded_rows) };
    }

    fn run(self: *Reader, io: std.Io, key: CacheKey, id: Text, offline: bool, limit: usize, pinned_min_pos: ?i64) ?ReadResult {
        defer self.done.store(true, .release);
        return read(io, key, id, offline, limit, pinned_min_pos) catch null;
    }

    pub fn poll(self: *Reader, io: std.Io, root: Text, s: *const Session, id: Text, offline: bool) void {
        if (self.job) |*job| {
            if (!self.done.load(.acquire)) return;
            const result = job.await(io);
            self.job = null;
            self.failed = result == null;
            if (result) |res| {
                self.messages.deinit();
                self.messages = res.messages;
                self.has_older = res.has_older;
                self.limit = res.applied_limit;
                if (self.requested_limit) |req| {
                    if (res.applied_limit >= req) {
                        self.requested_limit = null;
                        self.loading_older = false;
                    }
                } else {
                    self.loading_older = false;
                }
            } else {
                // Revert pending limit expansion on failure so Retry/next click does not double-increment.
                self.requested_limit = null;
                self.loading_older = false;
            }
        }
        if (self.dirty) {
            self.dirty = false;
            const key = CacheKey.fromSession(root, s) catch {
                self.failed = true;
                self.requested_limit = null;
                self.loading_older = false;
                return;
            };
            self.done.store(false, .monotonic);
            self.job = io.concurrent(run, .{ self, io, key, id, offline, self.effectiveLimit(), self.pinned_min_pos }) catch {
                self.failed = true;
                self.requested_limit = null;
                self.loading_older = false;
                return;
            };
        }
    }
    pub fn deinit(self: *Reader, io: std.Io) void {
        if (self.job) |*job| if (job.cancel(io)) |result| {
            var res = result;
            res.messages.deinit();
        };
        self.messages.deinit();
        self.* = .{};
    }
};

test "Matrix numeric timestamps survive decoding and encrypted content stays hidden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const item = (try message(arena.allocator(),
        \\{"type":"m.room.encrypted","sender":"@test:example.org","origin_server_ts":3720000,"content":{}}
    )).?;
    try std.testing.expectEqualStrings("01:02", item.time);
    try std.testing.expectEqualStrings("Encrypted message", item.body);
}

fn seedCachedRoom(io: std.Io, root: Text, s: *const Session) !void {
    const key = try CacheKey.fromSession(root, s);
    var db = try key.open(io);
    defer db.close();
    const raw_batch =
        \\{"next_batch":"s1","rooms":{"join":{"!cached:matrix.test":{"state_after":{"events":[{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$s1","origin_server_ts":1000,"content":{"name":"Offline room"}}]},"timeline":{"events":[{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":3720000,"content":{"msgtype":"m.text","body":"Cached hello"}}]}}}}}
    ;
    var parsed = try matrix.sync.parseBatch(gpa, raw_batch);
    defer parsed.deinit();
    var store = matrix.SyncStore.init(gpa);
    defer store.deinit();
    var changes = try store.apply(null, &parsed.value);
    defer changes.deinit();
    try db.save(gpa, changes);
}

fn finishActiveJob(worker: *Worker, io: std.Io, remembered: bool) !bool {
    for (0..400) |_| {
        if (worker.active_job == .none) return false;
        if (worker.done.load(.acquire)) {
            switch (worker.active_job) {
                .none => return false,
                .work => |*work| {
                    const res = work.future.await(io);
                    worker.active_job = .none;
                    return worker.applyWorkResult(res, remembered);
                },
                .sync_poll => |*job| {
                    const res = job.await(io);
                    worker.active_job = .none;
                    return worker.applySyncPollResult(res, false);
                },
            }
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.WorkerTimeout;
}

fn runOneStep(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    if (worker.active_job == .none) _ = worker.poll(io, root, s, store, remembered);
    _ = try finishActiveJob(worker, io, remembered);
}

fn runSyncCycle(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    const start_ready = worker.ready;
    for (0..8) |_| {
        _ = worker.poll(io, root, s, store, remembered);
        if (worker.active_job == .none) return;
        const was_sync = worker.active_job == .sync_poll;
        const changed = try finishActiveJob(worker, io, remembered);
        if (worker.offline or worker.storage_failed or worker.invalid_reason != null) return;
        if (was_sync and worker.pending_sync_update != null) {
            try runOneStep(worker, io, root, s, store, remembered);
            return;
        }
        if (changed and !start_ready and worker.ready) return;
    }
    return error.WorkerTimeout;
}

fn pollWorkerOnce(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    if (!worker.loaded) {
        try runOneStep(worker, io, root, s, store, remembered);
        return;
    }
    try runSyncCycle(worker, io, root, s, store, remembered);
}

test "offline restore loads cached rooms and timeline without sending any network request" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *session_mod.TestServer, _: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            return .{ .status = "500 Internal Server Error", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_offline",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    worker.startOffline();

    try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.loaded);
    try std.testing.expect(worker.offline);
    try std.testing.expect(!worker.ready);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expectEqualStrings("Offline room", worker.rooms.items[0].title);
    // Polling again while offline must stay idle and send zero requests.
    _ = worker.poll(io, root, &s, .unavailable, false);
    try std.testing.expect(!worker.isBusy());
    try std.testing.expectEqual(@as(usize, 0), server.requests.load(.acquire));

    var reader: Reader = .{ .dirty = true };
    defer reader.deinit(io);
    for (0..200) |_| {
        reader.poll(io, root, &s, "!cached:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(!reader.failed);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqualStrings("Cached hello", reader.messages.items[0].body);
    try std.testing.expectEqual(@as(usize, 0), server.requests.load(.acquire));
}

test "sync serializes token refresh, saves rotated tokens, and separates transient from invalid errors" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, auth_header: []const u8, body: []const u8) session_mod.TestServer.Reply {
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                _ = s.sync_calls.fetchAdd(1, .monotonic);
                const mode = s.mode.load(.acquire);
                if (mode == 1) return .{ .status = "500 Internal Server Error", .body = "{}" };
                if (mode == 2) return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"revoked\",\"soft_logout\":true}" };
                if (std.mem.eql(u8, auth_header, "Bearer tok_rotated")) {
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"s2\",\"rooms\":{\"join\":{\"!live:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$n1\",\"origin_server_ts\":2000,\"content\":{\"name\":\"Live room\"}}]}}}}}",
                    };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
            }
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = s.refresh_calls.fetchAdd(1, .monotonic);
                if (std.mem.find(u8, body, "ref_initial") != null) {
                    return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_rotated\",\"refresh_token\":\"ref_rotated\",\"expires_in_ms\":600000}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"bad refresh\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_expired",
        .refresh_token = "ref_initial",
    });
    defer s.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);

    // Step 1: initial local cache load.
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.loaded);
    // Step 2: sync hits 401, refreshes serially, saves rotated tokens, retries sync, succeeds!
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.ready);
    try std.testing.expect(!worker.offline);
    try std.testing.expect(!worker.save_warning);
    try std.testing.expect(!server.overlap_detected.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), server.refresh_calls.load(.acquire));
    try std.testing.expectEqualStrings("tok_rotated", s.access_token);
    try std.testing.expectEqualStrings("ref_rotated", s.refresh_token.?);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expectEqualStrings("Live room", worker.rooms.items[0].title);

    const stored = (try fake.readCopyAlloc(io, gpa)).?;
    defer session_mod.freeSecret(gpa, stored);
    var decoded = try session_mod.decode(gpa, stored);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualStrings("tok_rotated", decoded.access_token);
    try std.testing.expectEqualStrings("ref_rotated", decoded.refresh_token.?);

    // Step 3: transient 500 error marks offline, keeps cached rooms, preserves saved credentials!
    server.mode.store(1, .release);
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.offline);
    try std.testing.expect(worker.invalid_reason == null);
    try std.testing.expect(fake.hasSaved(io));
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);

    // Step 4: retry hits soft_logout 401 -> marks session invalid AND clears saved credentials!
    server.mode.store(2, .release);
    worker.retry();
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.invalid_reason != null);
    try std.testing.expect(!fake.hasSaved(io));
}

test "proactive refresh runs before sync and reports keyring write failures honestly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, auth_header: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = s.refresh_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_proactive\",\"refresh_token\":\"ref_proactive\",\"expires_in_ms\":600000}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                _ = s.sync_calls.fetchAdd(1, .monotonic);
                if (std.mem.eql(u8, auth_header, "Bearer tok_proactive")) {
                    return .{ .status = "200 OK", .body = "{\"next_batch\":\"s1\"}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"old token\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{ .fail_save = true };
    defer fake.deinit();

    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_soon_expired",
        .refresh_token = "ref_1",
        .expires_in_ms = 0,
    });
    defer s.deinit(gpa);

    var worker: Worker = .{};
    defer worker.deinit(io);
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.ready);
    // Proactive refresh ran before the very first /sync call, so only 1 /sync call occurred.
    try std.testing.expectEqual(@as(usize, 1), server.refresh_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), server.sync_calls.load(.acquire));
    try std.testing.expectEqualStrings("tok_proactive", s.access_token);
    try std.testing.expect(worker.save_warning);
    try std.testing.expect(worker.pending_token_save);

    // A subsequent offline error must NOT discard save_warning, and once the keyring recovers,
    // the next work step (e.g. after Retry or sync update) saves the rotated tokens and clears save_warning.
    fake.fail_save = false;
    worker.retry();
    try runOneStep(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(!worker.save_warning);
    try std.testing.expect(!worker.pending_token_save);
    const persisted = (try fake.readCopyAlloc(io, gpa)).?;
    defer session_mod.freeSecret(gpa, persisted);
    var decoded = try session_mod.decode(gpa, persisted);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualStrings("tok_proactive", decoded.access_token);
}

fn readTimeline(reader: *Reader, io: std.Io, root: Text, s: *const Session, room_id: Text, offline: bool) !void {
    reader.dirty = true;
    for (0..300) |_| {
        reader.poll(io, root, s, room_id, offline);
        if (reader.job == null and !reader.dirty) return;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.ReaderTimeout;
}

fn extractTxnId(target: []const u8) ?[]const u8 {
    const marker = "/send/m.room.message/";
    const idx = std.mem.find(u8, target, marker) orelse return null;
    const raw = target[idx + marker.len ..];
    const q = std.mem.findScalar(u8, raw, '?') orelse raw.len;
    return if (q > 0) raw[0..q] else null;
}

test "outbox enqueue, send, local echo, and sync reconciliation produce zero duplicates" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Capture = struct {
        txn_buf: [64]u8 = undefined,
        txn_len: usize = 0,
        body_buf: [256]u8 = undefined,
        body_len: usize = 0,
        sync_body_buf: [512]u8 = undefined,
        sync_body_len: usize = 0,
    };
    var cap: Capture = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, body: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(srv.userdata.?));
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target)) |txn| {
                const n = srv.send_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    @memcpy(c.txn_buf[0..txn.len], txn);
                    c.txn_len = txn.len;
                    @memcpy(c.body_buf[0..body.len], body);
                    c.body_len = body.len;
                    return .{ .status = "200 OK", .body = "{\"event_id\":\"$sent_1\"}" };
                }
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$sent_2\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const mode = srv.mode.load(.acquire);
                if (mode == 0) {
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"s1\",\"rooms\":{\"join\":{\"!r1:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$n1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"General\"}}]}}}}}",
                    };
                }
                if (mode == 1) {
                    // Deliver synced echo with matching unsigned.transaction_id.
                    const out = std.fmt.bufPrint(&c.sync_body_buf, "{{\"next_batch\":\"s2\",\"rooms\":{{\"join\":{{\"!r1:matrix.test\":{{\"timeline\":{{\"events\":[{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$sent_1\",\"origin_server_ts\":3720000,\"unsigned\":{{\"transaction_id\":\"{s}\"}},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Hello outbox\"}}}}]}}}}}}}}}}", .{c.txn_buf[0..c.txn_len]}) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
                    c.sync_body_len = out.len;
                    return .{ .status = "200 OK", .body = out };
                }
                if (mode == 2) {
                    // Deliver second synced echo matching by event_id only (no unsigned.transaction_id).
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"s3\",\"rooms\":{\"join\":{\"!r1:matrix.test\":{\"timeline\":{\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$sent_2\",\"origin_server_ts\":3780000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Second echo\"}}]}}}}}",
                    };
                }
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_send",
    });
    defer s.deinit(gpa);

    var worker: Worker = .{};
    defer worker.deinit(io);
    var reader: Reader = .{};
    defer reader.deinit(io);

    // Initial cache load + initial sync to discover unencrypted room.
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expect(!worker.rooms.items[0].encrypted);

    // 1. Enqueue durably off the UI thread; local echo appears immediately as pending.
    const req1 = worker.enqueueText("!r1:matrix.test", "Hello outbox") orelse return error.EnqueueFailed;
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    {
        var done_cmds = worker.takeCompletedCommands();
        defer Worker.freeCommandList(&done_cmds);
        try std.testing.expectEqual(@as(usize, 1), done_cmds.items.len);
        try std.testing.expectEqual(req1, done_cmds.items[0].enqueue.request_id);
        try std.testing.expectEqual(Worker.EnqueueStatus.acked, done_cmds.items[0].enqueue.status);
    }
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqualStrings("Hello outbox", reader.messages.items[0].body);
    try std.testing.expectEqual(Delivery.pending, reader.messages.items[0].delivery);
    try std.testing.expectEqual(@as(usize, 0), server.send_calls.load(.acquire));

    // 2. Next worker step flushes pending outbox entry; Reader shows .sent awaiting sync.
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 1), server.send_calls.load(.acquire));
    try std.testing.expect(cap.txn_len == 32);
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.sent, reader.messages.items[0].delivery);

    // 3. Sync delivers remote event with unsigned.transaction_id -> reconciled with zero duplicates and deleted from SQLite.
    server.mode.store(1, .release);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false);
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.synced, reader.messages.items[0].delivery);
    try std.testing.expectEqualStrings("Hello outbox", reader.messages.items[0].body);
    try std.testing.expectEqualStrings("$sent_1", reader.messages.items[0].event_id.?);
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var entries = try db.outbox(gpa);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 0), entries.items.len);
    }

    // 4. Second message reconciled by event_id alone (no unsigned.transaction_id).
    try std.testing.expect(worker.enqueueText("!r1:matrix.test", "Second echo") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false); // enqueue to SQLite
    try runOneStep(&worker, io, root, &s, .unavailable, false); // send -> .sent
    server.mode.store(2, .release);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false); // sync -> reconcile by event_id
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.synced, reader.messages.items[1].delivery);
    try std.testing.expectEqualStrings("Second echo", reader.messages.items[1].body);
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var entries = try db.outbox(gpa);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 0), entries.items.len);
    }
}

test "offline send queues durably, retries with same transaction_id, and reconciles cleanly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Capture = struct {
        txn1_buf: [64]u8 = undefined,
        txn1_len: usize = 0,
        txn2_buf: [64]u8 = undefined,
        txn2_len: usize = 0,
        sync_buf: [512]u8 = undefined,
    };
    var cap: Capture = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(srv.userdata.?));
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target)) |txn| {
                const n = srv.send_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    @memcpy(c.txn1_buf[0..txn.len], txn);
                    c.txn1_len = txn.len;
                    return .{ .status = "503 Service Unavailable", .body = "{}" };
                }
                @memcpy(c.txn2_buf[0..txn.len], txn);
                c.txn2_len = txn.len;
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$retry_ok\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const out = std.fmt.bufPrint(&c.sync_buf, "{{\"next_batch\":\"s2\",\"rooms\":{{\"join\":{{\"!cached:matrix.test\":{{\"timeline\":{{\"events\":[{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$retry_ok\",\"origin_server_ts\":3780000,\"unsigned\":{{\"transaction_id\":\"{s}\"}},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Offline message\"}}}}]}}}}}}}}}}", .{c.txn2_buf[0..c.txn2_len]}) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
                return .{ .status = "200 OK", .body = out };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_retry",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    var reader: Reader = .{};
    defer reader.deinit(io);

    worker.startOffline();
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    // Queue while offline -> zero network requests, persisted in SQLite, shown as queued_offline.
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Offline message") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 0), server.requests.load(.acquire));
    try std.testing.expect(worker.offline);
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", true);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.queued_offline, reader.messages.items[1].delivery);

    // Retry while send returns 503 -> stays pending with same txn id, worker goes offline.
    worker.verified = true;
    worker.retry();
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.offline);
    try std.testing.expectEqual(@as(usize, 1), server.send_calls.load(.acquire));
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var pending = try db.pendingOutbox(gpa);
        defer pending.deinit();
        try std.testing.expectEqual(@as(usize, 1), pending.items.len);
        try std.testing.expectEqualStrings(cap.txn1_buf[0..cap.txn1_len], pending.items[0].transaction_id);
    }

    // Retry again -> succeeds with EXACT SAME transaction_id -> sync reconciles cleanly.
    worker.retry();
    try runOneStep(&worker, io, root, &s, .unavailable, false); // send -> .sent
    try std.testing.expectEqual(@as(usize, 2), server.send_calls.load(.acquire));
    try std.testing.expectEqualStrings(cap.txn1_buf[0..cap.txn1_len], cap.txn2_buf[0..cap.txn2_len]);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false); // sync -> reconcile
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.synced, reader.messages.items[1].delivery);
    try std.testing.expectEqualStrings("Offline message", reader.messages.items[1].body);
}

test "terminal send failure marks outbox failed without invalidating session and dismiss deletes it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const mode = srv.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                if (mode == 1) return .{ .status = "200 OK", .body = "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}" };
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target) != null) {
                _ = srv.send_calls.fetchAdd(1, .monotonic);
                return .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"not allowed\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_term",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    var reader: Reader = .{};
    defer reader.deinit(io);

    try runOneStep(&worker, io, root, &s, .unavailable, false);
    // 1. 403 M_FORBIDDEN marks failed without logging user out.
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Forbidden text") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.invalid_reason == null);
    try std.testing.expect(!worker.offline);
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.failed, reader.messages.items[1].delivery);
    const failed_txn = try gpa.dupe(u8, reader.messages.items[1].transaction_id.?);
    defer gpa.free(failed_txn);

    // Dismiss removes the failed entry off the UI thread.
    try std.testing.expect(worker.dismissOutbox(failed_txn));
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);

    // 2. Room encrypted on server -> refuses plaintext send and marks failed.
    server.mode.store(1, .release);
    const sends_before = server.send_calls.load(.acquire);
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Must not send") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(sends_before, server.send_calls.load(.acquire));
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.failed, reader.messages.items[1].delivery);
}

test "sendText refreshes expired token serially and persists rotated tokens" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Capture = struct {
        txn1_buf: [64]u8 = undefined,
        txn1_len: usize = 0,
        txn2_buf: [64]u8 = undefined,
        txn2_len: usize = 0,
    };
    var cap: Capture = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, auth_header: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(srv.userdata.?));
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = srv.refresh_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_send_rotated\",\"refresh_token\":\"ref_send_rotated\",\"expires_in_ms\":600000}" };
            }
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target)) |txn| {
                const n = srv.send_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    @memcpy(c.txn1_buf[0..txn.len], txn);
                    c.txn1_len = txn.len;
                    return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
                }
                @memcpy(c.txn2_buf[0..txn.len], txn);
                c.txn2_len = txn.len;
                if (std.mem.eql(u8, auth_header, "Bearer tok_send_rotated")) {
                    return .{ .status = "200 OK", .body = "{\"event_id\":\"$rot_ok\"}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"still old\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_send_old",
        .refresh_token = "ref_send_old",
    });
    defer s.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &s);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    try runOneStep(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Refresh me") != null);
    try runOneStep(&worker, io, root, &s, fake.store(), true); // enqueue
    try runOneStep(&worker, io, root, &s, fake.store(), true); // send -> 401 -> refresh -> retry -> sent!

    try std.testing.expect(!server.overlap_detected.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), server.refresh_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), server.send_calls.load(.acquire));
    try std.testing.expectEqualStrings(cap.txn1_buf[0..cap.txn1_len], cap.txn2_buf[0..cap.txn2_len]);
    try std.testing.expectEqualStrings("tok_send_rotated", s.access_token);
    try std.testing.expectEqualStrings("ref_send_rotated", s.refresh_token.?);

    const saved = (try fake.readCopyAlloc(io, gpa)).?;
    defer session_mod.freeSecret(gpa, saved);
    var decoded = try session_mod.decode(gpa, saved);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualStrings("tok_send_rotated", decoded.access_token);
    try std.testing.expectEqualStrings("ref_send_rotated", decoded.refresh_token.?);
}

test "queuing a message cancels an idle long-poll sync promptly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target) != null) {
                _ = srv.send_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$fast\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const n = srv.sync_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    // Hold the first long-poll open until the test releases the server accept loop.
                    for (0..300) |_| {
                        if (srv.stopping.load(.acquire) or srv.mode.load(.acquire) == 1) break;
                        std.Io.sleep(srv.io, .fromMilliseconds(50), .awake) catch break;
                    }
                }
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_fast",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    try runOneStep(&worker, io, root, &s, .unavailable, false); // initial cache load
    try runOneStep(&worker, io, root, &s, .unavailable, false); // initial empty outbox check

    // Start the isolated long-poll sync and verify the server actually received `/sync`.
    _ = worker.poll(io, root, &s, .unavailable, false);
    for (0..200) |_| {
        if (server.sync_calls.load(.acquire) > 0 and worker.isSyncWaiting()) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), server.sync_calls.load(.acquire));
    try std.testing.expect(worker.isSyncWaiting());

    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Urgent") != null);
    // Poll cancels ONLY the isolated `/sync` long-poll and starts the local enqueue step immediately,
    // even while the server's held `/sync` handler has not yet returned.
    _ = worker.poll(io, root, &s, .unavailable, false);
    const cancel_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(cancel_ms < 2000);
    try std.testing.expect(!worker.isSyncWaiting());
    try runOneStep(&worker, io, root, &s, .unavailable, false); // finish local enqueue
    try runOneStep(&worker, io, root, &s, .unavailable, false); // flushOutbox sends immediately even while /sync is still held!
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), server.send_calls.load(.acquire));
    try std.testing.expect(elapsed_ms < 5000);
    server.mode.store(1, .release);
}

test "deinit drains accepted enqueues to SQLite and storage failure drops advanced sync client" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const mode = srv.mode.load(.acquire);
                if (mode == 0) return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
                // After retry from s1, server sees since=s1 again and returns s2 cleanly.
                if (std.mem.find(u8, target, "since=s1") != null) {
                    return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
                }
                return .{ .status = "500 Internal Server Error", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_drain",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    // 1. Enqueue and immediately close Worker before polling -> deinit drains to SQLite.
    {
        var worker: Worker = .{};
        defer worker.deinit(io);
        try runOneStep(&worker, io, root, &s, .unavailable, false); // populates last_key
        try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Sent right before close") != null);
    }
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var entries = try db.outbox(gpa);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expectEqualStrings("Sent right before close", entries.items[0].body);
        _ = try db.deleteOutbox(entries.items[0].transaction_id);
    }

    // 2. Sync poll advances client to s2, then SQLite open fails -> client is dropped so Retry reloads s1.
    var worker: Worker = .{};
    defer worker.deinit(io);
    try runOneStep(&worker, io, root, &s, .unavailable, false); // load cache (s1)
    try runOneStep(&worker, io, root, &s, .unavailable, false); // empty outbox flush
    try runOneStep(&worker, io, root, &s, .unavailable, false); // sync_poll returns s2
    try std.testing.expect(worker.pending_sync_update != null);
    // Fail SQLite open during the save step.
    try runOneStep(&worker, io, "relative/bad/path", &s, .unavailable, false);
    try std.testing.expect(worker.storage_failed);
    try std.testing.expect(worker.client == null);

    // Retry with valid root reloads durable checkpoint s1 and syncs cleanly to s2.
    server.mode.store(1, .release);
    worker.retry();
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.ready);
    try std.testing.expect(!worker.storage_failed);
}

fn seedPagedRoom(io: std.Io, root: Text, s: *const Session, room_id: Text, total: usize) !void {
    const key = try CacheKey.fromSession(root, s);
    var db = try key.open(io);
    defer db.close();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"next_batch\":\"p1\",\"rooms\":{\"join\":{\"");
    try body.appendSlice(gpa, room_id);
    try body.appendSlice(gpa, "\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$sn\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Paged room\"}}]},\"unread_notifications\":{\"notification_count\":4,\"highlight_count\":2},\"timeline\":{\"events\":[");
    for (0..total) |i| {
        if (i > 0) try body.append(gpa, ',');
        const ts: u64 = 1_700_000_000_000 + @as(u64, i) * 60_000;
        const ev = try std.fmt.allocPrint(gpa, "{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$ev_{d:0>3}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Message {d}\"}}}}", .{ i, ts, i });
        defer gpa.free(ev);
        try body.appendSlice(gpa, ev);
    }
    try body.appendSlice(gpa, "]}}}}}");

    var parsed = try matrix.sync.parseBatch(gpa, body.items);
    defer parsed.deinit();
    var store = matrix.SyncStore.init(gpa);
    defer store.deinit();
    var changes = try store.apply(null, &parsed.value);
    defer changes.deinit();
    try db.save(gpa, changes);
}

test "Reader paginates cached history, preserves messages while loading older, and exposes room unread counts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s = try Session.init(gpa, .{
        .base_url = "https://matrix.test",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_page",
    });
    defer s.deinit(gpa);
    try seedPagedRoom(io, root, &s, "!paged:matrix.test", 75);

    var worker: Worker = .{};
    defer worker.deinit(io);
    worker.startOffline();
    try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expectEqual(@as(u64, 4), worker.rooms.items[0].notification_count);
    try std.testing.expectEqual(@as(u64, 2), worker.rooms.items[0].highlight_count);

    var reader: Reader = .{};
    defer reader.deinit(io);
    try readTimeline(&reader, io, root, &s, "!paged:matrix.test", true);
    try std.testing.expect(!reader.failed);
    try std.testing.expect(reader.has_older);
    try std.testing.expectEqual(@as(usize, 50), reader.messages.items.len);
    // Chronological order: latest 50 events are indices 25..74.
    try std.testing.expectEqualStrings("Message 25", reader.messages.items[0].body);
    try std.testing.expectEqualStrings("Message 74", reader.messages.items[49].body);
    try std.testing.expect(reader.messages.items[0].timestamp_ms != null);

    var date_buf: [14]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01 UTC", formatUtcDate(0, &date_buf));
    try std.testing.expectEqualStrings("2023-11-14 UTC", formatUtcDate(utcDay(1_700_000_000_000), &date_buf));

    // Request older page: existing messages stay visible while loading_older is true.
    try std.testing.expect(reader.loadOlder());
    try std.testing.expect(reader.loading_older);
    try std.testing.expectEqual(@as(usize, 50), reader.messages.items.len);
    for (0..300) |_| {
        reader.poll(io, root, &s, "!paged:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(!reader.loading_older);
    try std.testing.expect(!reader.has_older);
    try std.testing.expectEqual(@as(usize, 75), reader.messages.items.len);
    try std.testing.expectEqualStrings("Message 0", reader.messages.items[0].body);
    try std.testing.expectEqualStrings("Message 74", reader.messages.items[74].body);
}

test "Reader reports has_older false when cached count equals exact page boundary" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s = try Session.init(gpa, .{
        .base_url = "https://matrix.test",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_exact",
    });
    defer s.deinit(gpa);
    try seedPagedRoom(io, root, &s, "!exact:matrix.test", 50);

    var reader: Reader = .{};
    defer reader.deinit(io);
    try readTimeline(&reader, io, root, &s, "!exact:matrix.test", true);
    try std.testing.expectEqual(@as(usize, 50), reader.messages.items.len);
    try std.testing.expect(!reader.has_older);
    try std.testing.expect(!reader.loadOlder());
}

test "Reader reverts requested_limit on failed loadOlder so next retry does not double-increment" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s = try Session.init(gpa, .{
        .base_url = "https://matrix.test",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_retry_limit",
    });
    defer s.deinit(gpa);
    try seedPagedRoom(io, root, &s, "!failpage:matrix.test", 120);

    var reader: Reader = .{};
    defer reader.deinit(io);
    try readTimeline(&reader, io, root, &s, "!failpage:matrix.test", true);
    try std.testing.expectEqual(@as(usize, 50), reader.limit);
    try std.testing.expect(reader.has_older);

    // Fail the expanded read using an invalid root path; applied limit must remain 50.
    try std.testing.expect(reader.loadOlder());
    for (0..300) |_| {
        reader.poll(io, "relative/bad/path", &s, "!failpage:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(reader.failed);
    try std.testing.expect(!reader.loading_older);
    try std.testing.expectEqual(@as(usize, 50), reader.limit);
    try std.testing.expect(reader.requested_limit == null);

    // Subsequent loadOlder advances by exactly one page (50 -> 100), not 150.
    try std.testing.expect(reader.loadOlder());
    for (0..300) |_| {
        reader.poll(io, root, &s, "!failpage:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(!reader.failed);
    try std.testing.expect(!reader.loading_older);
    try std.testing.expectEqual(@as(usize, 100), reader.limit);
    try std.testing.expectEqual(@as(usize, 100), reader.messages.items.len);
    try std.testing.expect(reader.has_older);
}
