const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Session = matrix.auth.Session;

pub const Room = struct { id: Text, title: Text };
pub const Message = struct { sender: Text, body: Text, time: Text };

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

fn message(a: std.mem.Allocator, raw: Text) !?Message {
    var doc = matrix.parseJson(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer doc.deinit();
    const event = doc.value;
    const kind = string(event, "type") orelse return null;
    const body = if (std.mem.eql(u8, kind, "m.room.encrypted")) "Encrypted message" else if (std.mem.eql(u8, kind, "m.room.message")) string(field(event, "content") orelse return null, "body") orelse return null else return null;
    const stamp = field(event, "origin_server_ts") orelse return null;
    // The SDK preserves JSON numbers as their original tokens.
    if (stamp != .number_string) return null;
    const millis = std.fmt.parseInt(u64, stamp.number_string, 10) catch return null;
    const minutes = millis / 60000;
    return .{ .sender = try a.dupe(u8, string(event, "sender") orelse return null), .body = try a.dupe(u8, body), .time = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ minutes / 60 % 24, minutes % 60 }) };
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

    const StepResult = union(enum) {
        rooms: struct {
            snapshot: Rooms,
            synced: bool,
            verified: bool,
            save_status: SaveStatus = .unchanged,
        },
        offline: struct {
            save_status: SaveStatus = .unchanged,
        },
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
    };

    http: ?matrix.HttpClient = null,
    client: ?matrix.SyncClient = null,
    done: std.atomic.Value(bool) = .init(false),
    job: ?std.Io.Future(StepResult) = null,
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

    pub fn startOffline(self: *Worker) void {
        self.offline = true;
        self.verified = false;
    }

    pub fn retry(self: *Worker) void {
        self.offline = false;
        self.storage_failed = false;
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
            try list.append(a, .{ .id = id, .title = try title(a, entry.value_ptr, id) });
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

    fn step(self: *Worker, io: std.Io, ctx: StepContext) StepResult {
        const key = CacheKey.fromSession(ctx.root, ctx.session) catch return .storage_failed;
        var db = key.open(io) catch return .storage_failed;
        defer db.close();

        if (self.http == null) self.http = matrix.HttpClient.init(gpa, io);
        if (self.client == null) {
            const saved = db.load(gpa) catch return .storage_failed;
            self.client = matrix.SyncClient.init(gpa, &self.http.?, ctx.session);
            self.client.?.store = saved;
            if (ctx.cache_only or !self.loaded) {
                const rooms = snapshotRooms(&self.client.?) catch return .storage_failed;
                return .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify } };
            }
        }
        if (ctx.cache_only) {
            const rooms = snapshotRooms(&self.client.?) catch return .storage_failed;
            return .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify } };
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

        // Refresh is serialized inside the single worker step so it never overlaps `SyncClient.next`.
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

        var retried_after_refresh = false;
        while (true) {
            var out = self.client.?.next(.{}) catch {
                self.dropClient();
                return .{ .offline = .{ .save_status = save_status } };
            };
            defer out.deinit(gpa);
            switch (out) {
                .updated => |*update| {
                    db.save(update.changes) catch {
                        self.dropClient();
                        return .storage_failed;
                    };
                    const rooms = snapshotRooms(&self.client.?) catch {
                        self.dropClient();
                        return .storage_failed;
                    };
                    return .{ .rooms = .{ .snapshot = rooms, .synced = true, .verified = true, .save_status = save_status } };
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

    fn run(self: *Worker, io: std.Io, ctx: StepContext) StepResult {
        defer self.done.store(true, .release);
        return self.step(io, ctx);
    }

    pub fn poll(self: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) bool {
        if (!self.deadline_initialized) {
            self.deadline_initialized = true;
            self.token_expires_at = session_mod.nextRefreshDeadline(io, s.expires_in_ms);
        }
        var changed = false;
        if (self.job) |*job| {
            if (!self.done.load(.acquire)) return false;
            const result = job.await(io);
            self.job = null;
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
                    changed = true;
                },
                .offline => |o| {
                    self.offline = true;
                    self.ready = false;
                    switch (o.save_status) {
                        .saved => self.save_warning = false,
                        .failed => self.save_warning = true,
                        .unchanged => {},
                    }
                },
                .storage_failed => {
                    self.storage_failed = true;
                    self.loaded = false;
                    self.ready = false;
                },
                .session_invalid => |reason| {
                    self.invalid_reason = reason;
                    self.ready = false;
                    return false;
                },
            }
        }
        if (self.invalid_reason != null or self.storage_failed) return changed;
        if (self.offline and self.loaded) return changed;
        const cache_only = self.offline and !self.loaded;
        self.done.store(false, .monotonic);
        self.job = io.concurrent(run, .{ self, io, StepContext{
            .root = root,
            .session = s,
            .store = store,
            .remembered = remembered,
            .cache_only = cache_only,
            .need_verify = !self.verified,
        } }) catch {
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

    fn read(io: std.Io, key: CacheKey, id: Text) !Messages {
        var db = try key.open(io);
        defer db.close();
        var result: Messages = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();
        var list: std.ArrayList(Message) = .empty;
        var before: ?i64 = null;
        for (0..10) |_| {
            var rows = try db.timeline(gpa, id, before, 10);
            defer rows.deinit();
            for (rows.items) |row| {
                before = row.position;
                if (try message(a, row.event.bytes)) |m| try list.append(a, m);
            }
            if (rows.items.len < 10) break;
        }
        std.mem.reverse(Message, list.items);
        result.items = list.items;
        return result;
    }

    fn run(self: *Reader, io: std.Io, key: CacheKey, id: Text) ?Messages {
        defer self.done.store(true, .release);
        return read(io, key, id) catch null;
    }

    pub fn poll(self: *Reader, io: std.Io, root: Text, s: *const Session, id: Text) void {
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
            self.job = io.concurrent(run, .{ self, io, key, id }) catch {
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
        reader.poll(io, root, &s, "!cached:matrix.test");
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
