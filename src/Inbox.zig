const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Session = matrix.auth.Session;

pub const Delivery = enum { synced, pending, queued_offline, sent, failed };
pub const Room = struct { id: Text, title: Text, encrypted: bool = false };
pub const Message = struct {
    sender: Text,
    body: Text,
    time: Text,
    delivery: Delivery = .synced,
    transaction_id: ?Text = null,
};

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
    return .{ .sender = try a.dupe(u8, string(event, "sender") orelse return null), .body = try a.dupe(u8, body), .time = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ minutes / 60 % 24, minutes % 60 }) };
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

    const PendingCommand = union(enum) {
        enqueue: struct {
            room_id: []u8,
            transaction_id: [32]u8,
            body: []u8,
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

    const StepResult = union(enum) {
        rooms: struct {
            snapshot: Rooms,
            synced: bool,
            verified: bool,
            save_status: SaveStatus = .unchanged,
            outbox_changed: bool = false,
        },
        offline: struct {
            save_status: SaveStatus = .unchanged,
            outbox_changed: bool = false,
        },
        interrupted,
        storage_failed,
        session_invalid: Text,

        fn deinit(self: *StepResult) void {
            if (self.* == .rooms) self.rooms.snapshot.deinit();
        }
    };

    const StepContext = struct {
        root: Text,
        session: *Session,
        store: SecretStore,
        remembered: bool,
        cache_only: bool,
        need_verify: bool,
        commands: []PendingCommand = &.{},
    };

    http: ?matrix.HttpClient = null,
    client: ?matrix.SyncClient = null,
    done: std.atomic.Value(bool) = .init(false),
    sync_waiting: std.atomic.Value(bool) = .init(false),
    job: ?std.Io.Future(StepResult) = null,
    commands: std.ArrayList(PendingCommand) = .empty,
    rooms: Rooms = .{},
    ready: bool = false,
    loaded: bool = false,
    offline: bool = false,
    storage_failed: bool = false,
    verified: bool = true,
    invalid_reason: ?Text = null,
    save_warning: bool = false,
    token_expires_at: ?std.Io.Timestamp = null,
    deadline_initialized: bool = false,

    pub fn hasFailed(self: *const Worker) bool {
        return self.offline or self.storage_failed or self.invalid_reason != null;
    }

    pub fn hasPendingCommands(self: *const Worker) bool {
        return self.commands.items.len > 0;
    }

    pub fn startOffline(self: *Worker) void {
        self.offline = true;
        self.verified = false;
    }

    pub fn retry(self: *Worker) void {
        self.offline = false;
        self.storage_failed = false;
    }

    /// Queues an outgoing text message to be persisted and sent off the UI thread.
    pub fn enqueueText(self: *Worker, io: std.Io, room_id: Text, body: Text) bool {
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) return false;
        const txn_id = matrix.send.newTransactionId(io);
        if (!matrix.send.isValid(.{ .room_id = room_id, .transaction_id = &txn_id, .body = body })) return false;
        const room_copy = gpa.dupe(u8, room_id) catch return false;
        errdefer gpa.free(room_copy);
        const body_copy = gpa.dupe(u8, body) catch return false;
        errdefer gpa.free(body_copy);
        self.commands.append(gpa, .{ .enqueue = .{
            .room_id = room_copy,
            .transaction_id = txn_id,
            .body = body_copy,
        } }) catch return false;
        return true;
    }

    /// Queues deletion of a failed or obsolete outbox entry off the UI thread.
    pub fn dismissOutbox(self: *Worker, transaction_id: Text) bool {
        if (transaction_id.len == 0) return false;
        const txn_copy = gpa.dupe(u8, transaction_id) catch return false;
        errdefer gpa.free(txn_copy);
        self.commands.append(gpa, .{ .dismiss = txn_copy }) catch return false;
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
            try list.append(a, .{ .id = id, .title = try title(a, entry.value_ptr, id), .encrypted = encrypted });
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

    fn invalidate(self: *Worker, io: std.Io, ctx: StepContext, reason: Text) StepResult {
        self.dropClient();
        if (ctx.remembered) ctx.store.clear(io) catch {};
        return .{ .session_invalid = reason };
    }

    fn applyCommands(db: *Store, commands: []const PendingCommand) !bool {
        var changed = false;
        for (commands) |cmd| {
            switch (cmd) {
                .enqueue => |e| {
                    _ = db.enqueueOutbox(.{
                        .room_id = e.room_id,
                        .transaction_id = &e.transaction_id,
                        .body = e.body,
                    }) catch |err| switch (err) {
                        error.DuplicateTransactionId, error.InvalidMessage => continue,
                        else => return err,
                    };
                    changed = true;
                },
                .dismiss => |txn| {
                    if (try db.deleteOutbox(txn)) changed = true;
                },
            }
        }
        return changed;
    }

    fn reconcileOutboxForRoom(db: *Store, room_id: Text, entries: []const matrix.Outbox.Entry) !bool {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var seen_events: std.StringHashMapUnmanaged(void) = .empty;
        var seen_txns: std.StringHashMapUnmanaged(void) = .empty;
        var before: ?i64 = null;
        while (true) {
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
            if (!std.mem.eql(u8, entry.room_id, room_id)) continue;
            const matched_txn = seen_txns.contains(entry.transaction_id);
            const matched_event = if (entry.event_id) |eid| seen_events.contains(eid) else false;
            if (matched_txn or matched_event) {
                if (try db.deleteOutbox(entry.transaction_id)) deleted = true;
            }
        }
        return deleted;
    }

    fn reconcileAllOutbox(db: *Store) !bool {
        var all = try db.outbox(gpa);
        defer all.deinit();
        if (all.items.len == 0) return false;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var checked: std.StringHashMapUnmanaged(void) = .empty;
        var deleted = false;
        for (all.items) |entry| {
            if (checked.contains(entry.room_id)) continue;
            try checked.put(a, entry.room_id, {});
            if (try reconcileOutboxForRoom(db, entry.room_id, all.items)) deleted = true;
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

    fn flushOutbox(self: *Worker, io: std.Io, db: *Store, ctx: StepContext, save_status: *SaveStatus) ?StepResult {
        var outbox_changed = reconcileAllOutbox(db) catch return .storage_failed;
        var pending = db.pendingOutbox(gpa) catch return .storage_failed;
        defer pending.deinit();
        for (pending.items) |entry| {
            var retried_after_refresh = false;
            while (true) {
                var out = self.client.?.sendText(gpa, entry.textMessage(), .{}) catch {
                    self.dropClient();
                    return .{ .offline = .{ .save_status = save_status.*, .outbox_changed = outbox_changed } };
                };
                defer out.deinit(gpa);
                switch (out) {
                    .sent => |sent| {
                        db.markOutboxSent(entry.transaction_id, sent.event_id) catch |err| switch (err) {
                            error.UnknownTransactionId, error.InvalidTransition, error.InvalidEventId => {},
                            else => return .storage_failed,
                        };
                        outbox_changed = true;
                        break;
                    },
                    .failed => |reason| {
                        if (!retried_after_refresh and session_mod.canRefreshSendFailure(reason) and ctx.session.refresh_token != null) {
                            retried_after_refresh = true;
                            const refreshed = session_mod.refreshAndSave(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                                self.dropClient();
                                return .{ .offline = .{ .save_status = save_status.*, .outbox_changed = outbox_changed } };
                            };
                            switch (refreshed) {
                                .refreshed => |r| {
                                    save_status.* = if (r.save_failed) .failed else .saved;
                                    self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                                    continue;
                                },
                                .offline => {
                                    self.dropClient();
                                    return .{ .offline = .{ .save_status = save_status.*, .outbox_changed = outbox_changed } };
                                },
                                .invalid => return self.invalidate(io, ctx, session_mod.invalid_session_message),
                            }
                        }
                        if (session_mod.isInvalidSessionSendFailure(reason)) {
                            return self.invalidate(io, ctx, session_mod.invalid_session_message);
                        }
                        switch (matrix.Outbox.classifyFailure(reason)) {
                            .terminal => {
                                db.markOutboxFailed(entry.transaction_id) catch |err| switch (err) {
                                    error.UnknownTransactionId, error.InvalidTransition => {},
                                    else => return .storage_failed,
                                };
                                outbox_changed = true;
                                break;
                            },
                            .retryable => {
                                self.dropClient();
                                return .{ .offline = .{ .save_status = save_status.*, .outbox_changed = outbox_changed } };
                            },
                        }
                    },
                }
            }
        }
        if (!outbox_changed) return null;
        const rooms = snapshotRooms(&self.client.?) catch return .storage_failed;
        return .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = true, .save_status = save_status.*, .outbox_changed = true } };
    }

    fn step(self: *Worker, io: std.Io, ctx: StepContext) StepResult {
        const key = CacheKey.fromSession(ctx.root, ctx.session) catch return .storage_failed;
        var db = key.open(io) catch return .storage_failed;
        defer db.close();

        var outbox_changed = false;
        if (ctx.commands.len > 0) {
            outbox_changed = applyCommands(&db, ctx.commands) catch return .storage_failed;
        }

        if (self.http == null) self.http = matrix.HttpClient.init(gpa, io);
        if (self.client == null) {
            const saved = db.load(gpa) catch return .storage_failed;
            self.client = matrix.SyncClient.init(gpa, &self.http.?, ctx.session);
            self.client.?.store = saved;
            if (ctx.cache_only or !self.loaded) {
                const rooms = snapshotRooms(&self.client.?) catch return .storage_failed;
                return .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify, .outbox_changed = outbox_changed } };
            }
        }
        if (ctx.cache_only or ctx.commands.len > 0) {
            const rooms = snapshotRooms(&self.client.?) catch return .storage_failed;
            return .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify, .outbox_changed = outbox_changed } };
        }

        var save_status: SaveStatus = .unchanged;
        if (ctx.need_verify) {
            const verified = session_mod.verify(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                self.dropClient();
                return .{ .offline = .{} };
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
                    return .{ .offline = .{ .save_status = save_status } };
                },
                .invalid => |msg| return self.invalidate(io, ctx, msg),
            }
        }

        // Refresh is serialized inside the single worker step so it never overlaps `SyncClient.next` or `sendText`.
        if (ctx.session.refresh_token != null and session_mod.shouldRefreshProactively(io, self.token_expires_at)) {
            const refreshed = session_mod.refreshAndSave(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                self.dropClient();
                return .{ .offline = .{ .save_status = save_status } };
            };
            switch (refreshed) {
                .refreshed => |r| {
                    save_status = if (r.save_failed) .failed else .saved;
                    self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                },
                .offline => {
                    self.dropClient();
                    return .{ .offline = .{ .save_status = save_status } };
                },
                .invalid => return self.invalidate(io, ctx, session_mod.invalid_session_message),
            }
        }

        if (self.flushOutbox(io, &db, ctx, &save_status)) |res| return res;

        var retried_after_refresh = false;
        while (true) {
            self.sync_waiting.store(true, .release);
            var out = self.client.?.next(.{}) catch |err| {
                self.sync_waiting.store(false, .release);
                if (err == error.Canceled) return .interrupted;
                self.dropClient();
                return .{ .offline = .{ .save_status = save_status } };
            };
            self.sync_waiting.store(false, .release);
            defer out.deinit(gpa);
            switch (out) {
                .updated => |*update| {
                    db.save(update.changes) catch {
                        self.dropClient();
                        return .storage_failed;
                    };
                    const reconciled = reconcileChangesOutbox(&db, update.changes) catch false;
                    const rooms = snapshotRooms(&self.client.?) catch {
                        self.dropClient();
                        return .storage_failed;
                    };
                    return .{ .rooms = .{ .snapshot = rooms, .synced = true, .verified = true, .save_status = save_status, .outbox_changed = reconciled } };
                },
                .failed => |reason| {
                    if (!retried_after_refresh and session_mod.canRefreshAfter(reason) and ctx.session.refresh_token != null) {
                        retried_after_refresh = true;
                        const refreshed = session_mod.refreshAndSave(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered) catch {
                            self.dropClient();
                            return .{ .offline = .{ .save_status = save_status } };
                        };
                        switch (refreshed) {
                            .refreshed => |r| {
                                save_status = if (r.save_failed) .failed else .saved;
                                self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                                continue;
                            },
                            .offline => {
                                self.dropClient();
                                return .{ .offline = .{ .save_status = save_status } };
                            },
                            .invalid => return self.invalidate(io, ctx, session_mod.invalid_session_message),
                        }
                    }
                    if (session_mod.classifySyncFailure(reason) == .invalid_session) {
                        return self.invalidate(io, ctx, session_mod.invalid_session_message);
                    }
                    self.dropClient();
                    return .{ .offline = .{ .save_status = save_status } };
                },
            }
        }
    }

    fn freeCommands(commands: []PendingCommand) void {
        if (commands.len == 0) return;
        for (commands) |*cmd| cmd.deinit();
        gpa.free(commands);
    }

    fn run(self: *Worker, io: std.Io, ctx: StepContext) StepResult {
        defer freeCommands(ctx.commands);
        defer self.sync_waiting.store(false, .release);
        defer self.done.store(true, .release);
        return self.step(io, ctx);
    }

    fn applyResult(self: *Worker, result: StepResult) bool {
        switch (result) {
            .rooms => |r| {
                self.rooms.deinit();
                self.rooms = r.snapshot;
                self.loaded = true;
                self.verified = r.verified;
                if (r.synced) self.ready = true;
                switch (r.save_status) {
                    .saved => self.save_warning = false,
                    .failed => self.save_warning = true,
                    .unchanged => {},
                }
                return true;
            },
            .offline => |o| {
                const was_offline = self.offline;
                self.offline = true;
                self.ready = false;
                switch (o.save_status) {
                    .saved => self.save_warning = false,
                    .failed => self.save_warning = true,
                    .unchanged => {},
                }
                return !was_offline or o.outbox_changed;
            },
            .interrupted => return false,
            .storage_failed => {
                self.storage_failed = true;
                self.loaded = false;
                self.ready = false;
                return false;
            },
            .session_invalid => |reason| {
                self.invalid_reason = reason;
                self.ready = false;
                return false;
            },
        }
    }

    pub fn poll(self: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) bool {
        if (!self.deadline_initialized) {
            self.deadline_initialized = true;
            self.token_expires_at = session_mod.nextRefreshDeadline(io, s.expires_in_ms);
        }
        var changed = false;
        if (self.job) |*job| {
            if (self.done.load(.acquire)) {
                const result = job.await(io);
                self.job = null;
                if (self.applyResult(result)) changed = true;
            } else if (self.commands.items.len > 0 and self.sync_waiting.load(.acquire)) {
                const result = job.cancel(io);
                self.job = null;
                self.sync_waiting.store(false, .release);
                if (self.applyResult(result)) changed = true;
            } else {
                return false;
            }
        }
        if (self.invalid_reason != null or self.storage_failed) return changed;
        if (self.offline and self.loaded and self.commands.items.len == 0) return changed;
        const cache_only = self.offline;
        const batch: []PendingCommand = self.commands.toOwnedSlice(gpa) catch &.{};
        self.done.store(false, .monotonic);
        self.job = io.concurrent(run, .{ self, io, StepContext{
            .root = root,
            .session = s,
            .store = store,
            .remembered = remembered,
            .cache_only = cache_only,
            .need_verify = !self.verified,
            .commands = batch,
        } }) catch {
            if (batch.len > 0) {
                self.commands.appendSlice(gpa, batch) catch {
                    freeCommands(batch);
                    self.offline = true;
                    return changed;
                };
                gpa.free(batch);
            }
            self.offline = true;
            return changed;
        };
        return changed;
    }

    pub fn deinit(self: *Worker, io: std.Io) void {
        if (self.job) |*job| {
            var result = job.cancel(io);
            result.deinit();
        }
        for (self.commands.items) |*cmd| cmd.deinit();
        self.commands.deinit(gpa);
        self.dropClient();
        if (self.http) |*http| http.deinit();
        self.rooms.deinit();
        self.* = .{};
    }
};

pub const Reader = struct {
    job: ?std.Io.Future(?Messages) = null,
    done: std.atomic.Value(bool) = .init(false),
    messages: Messages = .{},
    failed: bool = false,
    dirty: bool = false,

    fn read(io: std.Io, key: CacheKey, id: Text, offline: bool) !Messages {
        var db = try key.open(io);
        defer db.close();
        var result: Messages = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();
        var list: std.ArrayList(Message) = .empty;
        var seen_events: std.StringHashMapUnmanaged(void) = .empty;
        var seen_txns: std.StringHashMapUnmanaged(void) = .empty;
        var before: ?i64 = null;
        for (0..10) |_| {
            var rows = try db.timeline(gpa, id, before, 10);
            defer rows.deinit();
            for (rows.items) |row| {
                before = row.position;
                try seen_events.put(a, try a.dupe(u8, row.event_id), {});
                const decoded = try decodeTimelineEvent(a, row.event.bytes);
                if (decoded.txn_id) |txn| try seen_txns.put(a, txn, {});
                if (decoded.message) |m| try list.append(a, m);
            }
            if (rows.items.len < 10) break;
        }
        std.mem.reverse(Message, list.items);

        var outbox_entries = try db.roomOutbox(gpa, id);
        defer outbox_entries.deinit();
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
                .delivery = delivery,
                .transaction_id = try a.dupe(u8, entry.transaction_id),
            });
        }
        result.items = list.items;
        return result;
    }

    fn run(self: *Reader, io: std.Io, key: CacheKey, id: Text, offline: bool) ?Messages {
        defer self.done.store(true, .release);
        return read(io, key, id, offline) catch null;
    }

    pub fn poll(self: *Reader, io: std.Io, root: Text, s: *const Session, id: Text, offline: bool) void {
        if (self.job) |*job| {
            if (!self.done.load(.acquire)) return;
            const result = job.await(io);
            self.job = null;
            self.failed = result == null;
            if (result) |messages| {
                self.messages.deinit();
                self.messages = messages;
            }
        }
        if (self.dirty) {
            self.dirty = false;
            const key = CacheKey.fromSession(root, s) catch {
                self.failed = true;
                return;
            };
            self.done.store(false, .monotonic);
            self.job = io.concurrent(run, .{ self, io, key, id, offline }) catch {
                self.failed = true;
                return;
            };
        }
    }
    pub fn deinit(self: *Reader, io: std.Io) void {
        if (self.job) |*job| if (job.cancel(io)) |result| {
            var messages = result;
            messages.deinit();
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
    try db.save(changes);
}

fn pollWorkerOnce(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    _ = worker.poll(io, root, s, store, remembered);
    for (0..400) |_| {
        if (worker.job == null) return;
        if (worker.done.load(.acquire)) {
            _ = worker.poll(io, root, s, store, remembered);
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.WorkerTimeout;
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
    try std.testing.expect(worker.job == null);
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
}

fn runOneStep(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    _ = worker.poll(io, root, s, store, remembered);
    for (0..400) |_| {
        if (worker.job == null) return;
        if (worker.done.load(.acquire)) {
            const result = worker.job.?.await(io);
            worker.job = null;
            _ = worker.applyResult(result);
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.WorkerTimeout;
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
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expect(!worker.rooms.items[0].encrypted);

    // 1. Enqueue durably off the UI thread; local echo appears immediately as pending.
    try std.testing.expect(worker.enqueueText(io, "!r1:matrix.test", "Hello outbox"));
    try runOneStep(&worker, io, root, &s, .unavailable, false);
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
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.synced, reader.messages.items[0].delivery);
    try std.testing.expectEqualStrings("Hello outbox", reader.messages.items[0].body);
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var entries = try db.outbox(gpa);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 0), entries.items.len);
    }

    // 4. Second message reconciled by event_id alone (no unsigned.transaction_id).
    try std.testing.expect(worker.enqueueText(io, "!r1:matrix.test", "Second echo"));
    try runOneStep(&worker, io, root, &s, .unavailable, false); // enqueue to SQLite
    try runOneStep(&worker, io, root, &s, .unavailable, false); // send -> .sent
    server.mode.store(2, .release);
    try runOneStep(&worker, io, root, &s, .unavailable, false); // sync -> reconcile by event_id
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
    try std.testing.expect(worker.enqueueText(io, "!cached:matrix.test", "Offline message"));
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
    try runOneStep(&worker, io, root, &s, .unavailable, false); // sync -> reconcile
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
    try std.testing.expect(worker.enqueueText(io, "!cached:matrix.test", "Forbidden text"));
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
    try std.testing.expect(worker.enqueueText(io, "!cached:matrix.test", "Must not send"));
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
    try std.testing.expect(worker.enqueueText(io, "!cached:matrix.test", "Refresh me"));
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
    try runOneStep(&worker, io, root, &s, .unavailable, false);

    // Start the long-poll sync and wait until the server receives it.
    _ = worker.poll(io, root, &s, .unavailable, false);
    for (0..200) |_| {
        if (server.sync_calls.load(.acquire) > 0 and worker.sync_waiting.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(worker.sync_waiting.load(.acquire));

    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expect(worker.enqueueText(io, "!cached:matrix.test", "Urgent"));
    // First poll cancels the idle long-poll and starts the enqueue step immediately,
    // even while the server has not yet returned from /sync.
    _ = worker.poll(io, root, &s, .unavailable, false);
    const cancel_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(cancel_ms < 2000);
    // Release the single-threaded test server's held /sync handler so it can accept /send.
    server.mode.store(1, .release);
    for (0..200) |_| {
        if (worker.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try runOneStep(&worker, io, root, &s, .unavailable, false); // flushOutbox
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), server.send_calls.load(.acquire));
    try std.testing.expect(elapsed_ms < 5000);
}
