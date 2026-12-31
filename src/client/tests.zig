//! Behavior of the worker, its actions and the reader against a loopback homeserver.
const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const SecretStore = @import("../SecretStore.zig");
const session_mod = @import("../session.zig");
const Inbox = @import("../Inbox.zig");
const Action = @import("Action.zig");
test {
    _ = Action.Relations;
}
const Crypto = @import("Crypto.zig");
const Media = @import("Media.zig");
const TestHomeserver = @import("TestHomeserver.zig");
const TestServer = session_mod.TestServer;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const secret_room = "!secret:matrix.test";
const plain_room = "!plain:matrix.test";
pub const rooms = [_]TestHomeserver.Room{
    .{ .id = secret_room, .encrypted = true, .members = &.{ alice, bob } },
    .{ .id = plain_room, .encrypted = false, .members = &.{ alice, bob } },
};

/// One signed-in device with its own data directory and keyring.
pub const Party = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    keyring: SecretStore.Fake = .{},
    remembered: bool,
    session: matrix.auth.Session,
    worker: Inbox.Worker = .{},

    pub fn start(self: *Party, server: *const TestServer, user: Text, device: Text, remembered: bool) !void {
        var url: [64]u8 = undefined;
        var token: [64]u8 = undefined;
        var refresh: [64]u8 = undefined;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        self.* = .{
            .root = try tmp.dir.realPathFileAlloc(io, ".", gpa),
            .tmp = tmp,
            .remembered = remembered,
            .session = try matrix.auth.Session.init(gpa, .{
                .base_url = try server.baseUrl(&url),
                .scheme_policy = session_mod.scheme_policy,
                .user_id = user,
                .device_id = device,
                .access_token = try std.fmt.bufPrint(&token, "tok-{s}", .{device}),
                .refresh_token = try std.fmt.bufPrint(&refresh, "ref-{s}", .{device}),
            }),
        };
        if (remembered) try session_mod.save(self.keyring.store(), io, gpa, &self.session, null);
    }

    pub fn deinit(self: *Party) void {
        self.worker.deinit(io);
        self.session.deinit(gpa);
        self.keyring.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    /// Like closing and opening the app.
    pub fn restart(self: *Party) void {
        self.worker.deinit(io);
    }

    pub fn poll(self: *Party) void {
        _ = self.worker.poll(io, self.root, &self.session, self.keyring.store(), self.remembered);
    }

    /// Runs until the worker saved `count` more syncs, and sent everything they caused.
    pub fn sync(self: *Party, count: usize) !void {
        var synced: usize = 0;
        for (0..4000) |_| {
            const is_received = self.worker.active_job == .sync_poll and self.worker.done.load(.acquire);
            self.poll();
            if (self.worker.offline or self.worker.storage_failed or self.worker.invalid_reason != null) return error.WorkerStopped;
            if (is_received) synced += 1;
            if (synced >= count and self.worker.active_job == .sync_poll) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    fn finish(self: *Party, id: u64) !Action {
        for (0..60_000) |_| {
            self.poll();
            for (self.worker.completed_actions.items, 0..) |action, index| {
                if (action.id == id) return self.worker.completed_actions.orderedRemove(index);
            }
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    /// The caller frees the returned action.
    pub fn act(self: *Party, request: Action.Request) !Action {
        return self.finish(self.worker.submit(request) orelse return error.Refused);
    }

    pub fn expectOutcome(self: *Party, request: Action.Request, tag: std.meta.Tag(Action.Outcome)) !void {
        var action = try self.act(request);
        defer action.deinit();
        if (action.outcome.? != tag) {
            if (action.outcome.? == .failed) std.debug.print("{t} failed: {any}\n", .{ request, action.outcome.?.failed });
            try std.testing.expectEqual(tag, std.meta.activeTag(action.outcome.?));
        }
    }

    pub fn expectFailure(self: *Party, request: Action.Request, kind: Action.Failure.Kind) !Action.Failure {
        var action = try self.act(request);
        defer action.deinit();
        try std.testing.expect(action.outcome.? == .failed);
        try std.testing.expectEqual(kind, action.outcome.?.failed.kind);
        return action.outcome.?.failed;
    }

    /// Free the result with `Reader.deinit`.
    pub fn read(self: *Party, room: Text, filter: Inbox.Reader.Filter) !Inbox.Reader {
        var reader: Inbox.Reader = .{ .crypto = &self.worker.crypto, .filter = filter, .dirty = true };
        for (0..4000) |_| {
            reader.poll(io, self.root, &self.session, room, self.worker.offline);
            if (reader.job == null and !reader.dirty) break;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        // The reader moves to the caller, so no job may hold its address.
        try std.testing.expect(reader.job == null and !reader.failed);
        return reader;
    }

    /// Sends a text and waits until the outbox was flushed.
    pub fn send(self: *Party, room: Text, body: Text) !void {
        _ = self.worker.enqueueText(room, body) orelse return error.Refused;
        try self.sync(1);
    }

    /// Like `send`, but uses Retry when the connection is lost.
    fn sendPatiently(self: *Party, room: Text, body: Text) !void {
        self.send(room, body) catch |err| {
            if (err != error.WorkerStopped or !self.worker.offline) return err;
            self.worker.retry();
            try self.sync(1);
        };
    }

    /// Creates a file in the data directory. The caller frees its path.
    fn writeFile(self: *Party, name: Text, data: Text) ![]u8 {
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
        return std.fs.path.join(gpa, &.{ self.root, name });
    }

    fn verification(self: *const Party) !Crypto.Verification {
        const items = self.worker.verifications.items;
        return if (items.len == 0) error.NoVerification else items[items.len - 1];
    }

    /// Whether any file of the data directory contains `needle`.
    pub fn diskContains(self: *Party, needle: Text) !bool {
        return dirContains(self.tmp.dir, needle);
    }
};

/// Whether a file under `dir` has these bytes. The app may still be using the files.
pub fn dirContains(dir: std.Io.Dir, needle: Text) !bool {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try readBusyFile(entry.dir, entry.basename) orelse continue;
        defer gpa.free(bytes);
        if (std.mem.find(u8, bytes, needle) != null) return true;
    }
    return false;
}

/// Null if the file is gone, as SQLite removes its journals. Windows refuses to open one while that
/// is under way.
fn readBusyFile(dir: std.Io.Dir, name: Text) !?[]u8 {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        return dir.readFileAlloc(io, name, gpa, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            error.OutOfMemory, error.StreamTooLong => return err,
            else => {
                if (tries == 1000) return err;
                try std.Io.sleep(io, .fromMilliseconds(5), .awake);
                continue;
            },
        };
    }
}

pub fn startAll(hub: *TestHomeserver, parties: []const struct { *Party, Text, Text }) !void {
    for (parties) |party| {
        try hub.register(party[1], party[2]);
        try party[0].start(&hub.server, party[1], party[2], false);
    }
}

const EmptySync = struct {
    fn reply(target: Text) ?TestServer.Reply {
        if (std.mem.eql(u8, target, "/_matrix/client/versions")) return .{ .status = "200 OK", .body = "{\"versions\":[\"v1.19\"]}" };
        if (std.mem.find(u8, target, "/sync") != null) return .{ .status = "200 OK", .body = "{\"next_batch\":\"s1\"}" };
        if (std.mem.find(u8, target, "/keys/") != null) return .{ .status = "200 OK", .body = "{\"one_time_key_counts\":{}}" };
        if (std.mem.endsWith(u8, target, "/refresh")) return .{ .status = "200 OK", .body = "{\"access_token\":\"tok-NEW\",\"refresh_token\":\"ref-2\"}" };
        return null;
    }
};

test "a limited sync shows a gap, and backfill closes it page by page after one token refresh" {
    const message = struct {
        fn of(comptime id: Text) Text {
            return "{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$" ++ id ++ "\",\"origin_server_ts\":1000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"" ++ id ++ "\"}}";
        }
    }.of;
    const room = "{\"rooms\":{\"join\":{\"!plain:matrix.test\":{\"timeline\":{";
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *TestServer, target: Text, auth: Text, _: Text) TestServer.Reply {
            if (std.mem.find(u8, target, "/messages?") != null) {
                _ = s.send_calls.fetchAdd(1, .monotonic);
                if (std.mem.eql(u8, auth, "Bearer tok-A")) return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
                if (std.mem.find(u8, target, "dir=b") == null or std.mem.find(u8, target, "to=s1") == null) return .{ .status = "400 Bad Request", .body = "{}" };
                if (std.mem.find(u8, target, "from=p9") != null) return .{ .status = "200 OK", .body = comptime ("{\"start\":\"p9\",\"end\":\"p5\",\"chunk\":[" ++ message("m4") ++ "," ++ message("m3") ++ "]}") };
                return .{ .status = "200 OK", .body = comptime ("{\"start\":\"p5\",\"chunk\":[" ++ message("m2") ++ "]}") };
            }
            if (std.mem.find(u8, target, "since=s1") != null) return .{ .status = "200 OK", .body = comptime (room ++ "\"limited\":true,\"prev_batch\":\"p9\",\"events\":[" ++ message("m5") ++ "]}}}},\"next_batch\":\"s2\"}") };
            if (std.mem.find(u8, target, "since=s2") != null) return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
            if (std.mem.find(u8, target, "/sync") != null) return .{ .status = "200 OK", .body = comptime (room ++ "\"events\":[" ++ message("m1") ++ "]}}}},\"next_batch\":\"s1\"}") };
            if (std.mem.endsWith(u8, target, "/refresh")) _ = s.refresh_calls.fetchAdd(1, .monotonic);
            return EmptySync.reply(target) orelse .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    var a: Party = undefined;
    try a.start(&server, alice, "A", false);
    defer a.deinit();
    try a.sync(2);

    {
        var reader = try a.read(plain_room, .all);
        defer reader.deinit(io);
        try std.testing.expect(reader.has_server_gap);
        try std.testing.expectEqualStrings("p9", reader.gap_token.?);
        // Between the two messages.
        const position = reader.gap_position.?;
        try std.testing.expect(reader.messages.items[0].position.? < position and position <= reader.messages.items[1].position.?);
    }
    for ([_]struct { usize, bool }{ .{ 2, true }, .{ 1, false }, .{ 0, false } }) |expected| {
        var action = try a.finish(a.worker.backfillRoom(plain_room).?);
        defer action.deinit();
        try std.testing.expect(action.outcome.? == .backfilled);
        try std.testing.expectEqual(expected[0], action.outcome.?.backfilled.saved);
        try std.testing.expectEqual(expected[1], action.outcome.?.backfilled.more);
    }
    var reader = try a.read(plain_room, .all);
    defer reader.deinit(io);
    try std.testing.expect(!reader.has_server_gap);
    try std.testing.expectEqual(null, reader.gap_token);
    try std.testing.expectEqual(5, reader.messages.items.len);
    for (reader.messages.items, [_]Text{ "m1", "m2", "m3", "m4", "m5" }) |item, body| try std.testing.expectEqualStrings(body, item.body);
    // The refused page, then the two pages. Without a gap nothing is asked.
    try std.testing.expectEqual(3, server.send_calls.load(.acquire));
    try std.testing.expectEqual(1, server.refresh_calls.load(.acquire));
}

const Recorder = struct {
    mutex: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(gpa),
    lines: std.ArrayList(Text) = .empty,
    next: ?TestServer.Reply = null,

    fn handle(server: *TestServer, request: TestServer.Request) TestServer.Reply {
        const self: *Recorder = @ptrCast(@alignCast(server.userdata.?));
        if (std.mem.endsWith(u8, request.target, "/refresh")) _ = server.refresh_calls.fetchAdd(1, .monotonic);
        if (EmptySync.reply(request.target)) |known| return known;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const a = self.arena.allocator();
        const line = std.fmt.allocPrint(a, "{s} {s} {s}", .{ request.method, request.target["/_matrix/client/v3/".len..], request.body }) catch unreachable;
        self.lines.append(a, line) catch unreachable;
        if (self.next) |once| {
            self.next = null;
            return once;
        }
        if (std.mem.find(u8, line, "createRoom") != null or std.mem.find(u8, line, "join/") != null) return .{ .status = "200 OK", .body = "{\"room_id\":\"!new:matrix.test\"}" };
        if (std.mem.find(u8, line, "/filter") != null) return .{ .status = "200 OK", .body = "{\"filter_id\":\"f1\"}" };
        return .{ .status = "200 OK", .body = "{}" };
    }

    fn unused(_: *TestServer, _: Text, _: Text, _: Text) TestServer.Reply {
        unreachable;
    }
};

test "room actions send their request, refresh an expired token once, and report typed failures" {
    var recorder: Recorder = .{};
    defer recorder.arena.deinit();
    var server: TestServer = undefined;
    try server.start(io, Recorder.unused);
    server.userdata = &recorder;
    server.request_handler = Recorder.handle;
    defer server.deinit();
    var a: Party = undefined;
    try a.start(&server, alice, "A", false);
    defer a.deinit();
    try a.sync(1);

    const id = "!new:matrix.test";
    {
        var action = try a.finish(a.worker.createRoom(.{ .options = .{ .name = "Plans", .invite = &.{bob} }, .encrypted = true }).?);
        defer action.deinit();
        try std.testing.expectEqualStrings(id, action.outcome.?.room_id);
    }
    const requests = [_]struct { Action.Request, std.meta.Tag(Action.Outcome), Text }{
        .{ .{ .join_room = .{ .room = "#plans:matrix.test", .via = &.{"matrix.test"} } }, .room_id, "POST join/%23plans%3Amatrix.test?via=matrix.test {}" },
        .{ .{ .leave_room = .{ .room_id = id } }, .done, "POST rooms/%21new%3Amatrix.test/leave {}" },
        .{ .{ .invite_user = .{ .room_id = id, .user_id = bob } }, .done, "POST rooms/%21new%3Amatrix.test/invite {\"user_id\":\"@bob:matrix.test\"}" },
        .{ .{ .set_typing = .{ .room_id = id, .typing = true } }, .done, "PUT rooms/%21new%3Amatrix.test/typing/%40alice%3Amatrix.test {\"typing\":true,\"timeout\":30000}" },
        .{ .{ .send_receipt = .{ .room_id = id, .event_id = "$e", .kind = .read_private } }, .done, "POST rooms/%21new%3Amatrix.test/receipt/m.read.private/%24e {}" },
        .{ .{ .set_read_markers = .{ .room_id = id, .fully_read = "$e", .read = "$e" } }, .done, "POST rooms/%21new%3Amatrix.test/read_markers {\"m.fully_read\":\"$e\",\"m.read\":\"$e\"}" },
        .{ .{ .upload_filter = "{\"room\":{}}" }, .filter_id, "POST user/%40alice%3Amatrix.test/filter {\"room\":{}}" },
    };
    for (requests) |request| {
        try a.expectOutcome(request[0], request[1]);
        try std.testing.expectEqualStrings(request[2], recorder.lines.items[recorder.lines.items.len - 1]);
    }
    try std.testing.expect(std.mem.find(u8, recorder.lines.items[0], "\"invite\":[\"@bob:matrix.test\"]") != null);
    try std.testing.expect(std.mem.find(u8, recorder.lines.items[0], "m.megolm.v1.aes-sha2") != null);

    // One refresh, then the same request again.
    const before = recorder.lines.items.len;
    recorder.next = .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
    try a.expectOutcome(requests[1][0], .done);
    try std.testing.expectEqual(before + 2, recorder.lines.items.len);
    try std.testing.expectEqual(1, server.refresh_calls.load(.acquire));
    try std.testing.expectEqualStrings("tok-NEW", a.session.access_token);

    recorder.next = .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
    try std.testing.expect(!(try a.expectFailure(requests[2][0], .forbidden)).retryable);
    recorder.next = .{ .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"slow\",\"retry_after_ms\":1500}" };
    const limited = try a.expectFailure(requests[2][0], .rate_limited);
    try std.testing.expect(limited.retryable);
    try std.testing.expectEqual(1500, limited.retry_after_ms);
    // A refused action affects neither the session nor the connection.
    try std.testing.expect(a.worker.invalid_reason == null and !a.worker.offline);

    const sent = recorder.lines.items.len;
    _ = try a.expectFailure(.{ .invite_user = .{ .room_id = id, .user_id = "not a user" } }, .invalid_request);
    a.worker.offline = true;
    _ = try a.expectFailure(requests[2][0], .offline);
    try std.testing.expectEqual(sent, recorder.lines.items.len);
}

test "a rate limited outbox reports the server delay and keeps the transaction for Retry" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);

    hub.fault = .{ .match = "/send/m.room.message/", .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"slow\",\"retry_after_ms\":90000}" };
    try std.testing.expectError(error.WorkerStopped, a.send(plain_room, "hello"));
    try std.testing.expect(a.worker.offline);
    try std.testing.expectEqual(.rate_limited, a.worker.outbox_failure.?.kind);
    // Longer than the SDK would wait on its own, so the user has to know it.
    try std.testing.expectEqual(90000, a.worker.outbox_failure.?.retry_after_ms);
    {
        var reader = try a.read(plain_room, .all);
        defer reader.deinit(io);
        try std.testing.expectEqual(.queued_offline, reader.messages.items[0].delivery);
    }
    a.worker.retry();
    try std.testing.expect(a.worker.outbox_failure == null);
    try a.sync(2);
    var reader = try a.read(plain_room, .all);
    defer reader.deinit(io);
    // The echo replaced the queued entry in the same transaction.
    try std.testing.expectEqual(1, reader.messages.items.len);
    try std.testing.expectEqual(.synced, reader.messages.items[0].delivery);
    try std.testing.expectEqual(2, hub.count("/send/m.room.message/"));
    try std.testing.expectEqual(1, hub.events.items.len);
}

test "without crypto an encrypted room refuses text and media before anything is uploaded" {
    if (Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    try std.testing.expectEqual(.disabled, a.worker.crypto.getStatus());

    try a.send(secret_room, "must stay here");
    const path = try a.writeFile("photo.png", "must stay here");
    defer gpa.free(path);
    _ = try a.expectFailure(.{ .send_media = .{ .room_id = secret_room, .path = path } }, .crypto_disabled);
    _ = try a.expectFailure(.cross_signing_status, .crypto_disabled);
    try hub.expectNeverReceived("must stay here");
    try std.testing.expectEqual(0, hub.count("/send/"));
    try std.testing.expectEqual(0, hub.count("/v3/upload"));

    try hub.receive(secret_room, "@bob:matrix.test", "m.room.encrypted", "{}");
    // The first of them can have been answered before the event came.
    try a.sync(2);
    var reader = try a.read(secret_room, .all);
    defer reader.deinit(io);
    try std.testing.expectEqual(2, reader.messages.items.len);
    const received = reader.messages.items[0];
    try std.testing.expect(received.encrypted and !received.decrypted and !received.verified);
    try std.testing.expectEqual(.crypto_disabled, received.decrypt_error.?);
    try std.testing.expectEqualStrings("Encrypted message", received.body);
    try std.testing.expectEqual(.failed, reader.messages.items[1].delivery);
}

test "media messages are parsed, listed, and shown without media when malformed" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    for ([_]Text{
        \\{"msgtype":"m.text","body":"hello"}
        ,
        \\{"msgtype":"m.image","body":"cat.png","url":"mxc://matrix.test/cat","info":{"mimetype":"image/png","size":3,"w":4,"h":5}}
        ,
        \\{"msgtype":"m.image","body":"broken.png","url":"https://matrix.test/cat"}
        ,
        \\{"msgtype":"m.file","body":"secret.pdf","file":{"v":"v1","url":"mxc://matrix.test/x"}}
        ,
        \\{"msgtype":"m.audio","body":"Song","filename":"song.ogg","url":"mxc://matrix.test/song","info":{"duration":9000}}
        ,
        \\{"msgtype":"m.video","body":"clip.mp4","url":"mxc://matrix.test/clip"}
    }) |content| try hub.receiveMessage(plain_room, bob, content);
    try a.sync(1);

    var all = try a.read(plain_room, .all);
    defer all.deinit(io);
    try std.testing.expectEqual(6, all.messages.items.len);
    try std.testing.expectEqual(null, all.messages.items[0].media);
    try std.testing.expectEqual(null, all.messages.items[2].media);
    try std.testing.expectEqual(null, all.messages.items[3].media);

    var listed = try a.read(plain_room, .media);
    defer listed.deinit(io);
    try std.testing.expectEqual(3, listed.messages.items.len);
    const image = listed.messages.items[0].media.?;
    try std.testing.expectEqual(.image, image.msgtype);
    try std.testing.expectEqualStrings("mxc://matrix.test/cat", image.source.plain.bytes);
    try std.testing.expectEqual(4, image.info.?.w);
    try std.testing.expectEqualStrings("song.ogg", listed.messages.items[1].media.?.filename.?);
    try std.testing.expectEqual(.video, listed.messages.items[2].media.?.msgtype);
}

test "plain media is uploaded within the server limit, sent, and downloaded once" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    const bytes = "synthetic picture";
    const path = try a.writeFile("cat.png", bytes);
    defer gpa.free(path);
    const upload: Action.Request = .{ .send_media = .{ .room_id = plain_room, .path = path, .msgtype = .image, .content_type = "image/png", .caption = "A cat", .width = 4, .height = 5 } };

    hub.max_upload = bytes.len - 1;
    _ = try a.expectFailure(upload, .too_large);
    try std.testing.expectEqual(0, hub.count("/v3/upload"));
    try std.testing.expectEqual(bytes.len - 1, a.worker.media.upload_limit.load(.monotonic));
    hub.max_upload = 1024;
    // The refused token is refreshed, and the transfer repeats.
    hub.fault = .{ .match = "/v3/upload", .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
    try a.expectOutcome(upload, .sent);
    try std.testing.expectEqual(1, hub.count("/refresh"));
    try std.testing.expectEqual(2, hub.count("/v3/upload?filename=cat.png"));
    try std.testing.expectEqualStrings(bytes, hub.media.items[0].bytes);

    try a.sync(2);
    var reader = try a.read(plain_room, .media);
    defer reader.deinit(io);
    const media = reader.messages.items[0].media.?;
    try std.testing.expectEqualStrings("A cat", media.body);
    try std.testing.expectEqualStrings("cat.png", media.filename.?);
    try std.testing.expectEqual(bytes.len, media.info.?.size);

    for (0..2) |_| {
        var fetched = try a.act(.{ .fetch_media = .{ .source = media.source } });
        defer fetched.deinit();
        try std.testing.expectEqualStrings(bytes, fetched.outcome.?.media.bytes);
        try std.testing.expectEqualStrings("image/png", fetched.outcome.?.media.content_type.?);
    }
    try std.testing.expectEqual(1, hub.count("/media/download/"));
    try a.expectOutcome(.{ .fetch_thumbnail = .{ .content = media, .width = 32, .height = 32 } }, .media);
    try a.expectOutcome(.{ .fetch_thumbnail = .{ .content = media, .width = 32, .height = 32 } }, .media);
    try std.testing.expectEqual(1, hub.count("/media/thumbnail/"));

    // The file of the user is not replaced unless asked.
    _ = try a.expectFailure(.{ .save_media = .{ .source = media.source, .path = path } }, .file_exists);
    const copy = try std.fs.path.join(gpa, &.{ a.root, "copy.png" });
    defer gpa.free(copy);
    try a.expectOutcome(.{ .save_media = .{ .source = media.source, .path = copy } }, .done);
    try a.expectOutcome(.{ .save_media = .{ .source = media.source, .path = path, .overwrite = true } }, .done);
    const saved = try a.tmp.dir.readFileAlloc(io, "copy.png", gpa, .limited(1024));
    defer gpa.free(saved);
    try std.testing.expectEqualStrings(bytes, saved);

    // Cached media needs no connection, and an upload does.
    a.worker.offline = true;
    try a.expectOutcome(.{ .fetch_media = .{ .source = media.source } }, .media);
    _ = try a.expectFailure(upload, .offline);
}

test "a transfer is canceled before and while it runs" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    const uri = try hub.addMedia("slow");
    hub.hold_media.store(true, .release);
    defer hub.hold_media.store(false, .release);
    const request: Action.Request = .{ .fetch_media = .{ .source = .{ .plain = try .parse(uri) } } };
    const running = a.worker.submit(request).?;
    // The sync loop goes on during a transfer.
    try a.sync(2);
    try std.testing.expect(a.worker.media.progress(running) != null);
    const queued = a.worker.submit(request).?;
    try std.testing.expect(a.worker.cancelAction(io, queued));
    try std.testing.expect(a.worker.cancelAction(io, running));
    for ([_]u64{ running, queued }) |id| {
        var action = try a.finish(id);
        defer action.deinit();
        try std.testing.expectEqual(.canceled, action.outcome.?.failed.kind);
    }
    try std.testing.expect(!a.worker.cancelAction(io, running));
    try std.testing.expect(!a.worker.media.isBusy());
}

test "a file that is on its way is not fetched a second time" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    const request: Action.Request = .{ .fetch_media = .{ .source = .{ .plain = try .parse(try hub.addMedia("slow")) } } };
    const other: Action.Request = .{ .fetch_media = .{ .source = .{ .plain = try .parse(try hub.addMedia("other")) } } };
    hub.hold_media.store(true, .release);
    defer hub.hold_media.store(false, .release);
    const first = a.worker.submit(request).?;
    const second = a.worker.submit(request).?;
    const third = a.worker.submit(other).?;
    try a.sync(1);
    // It waits, and holds up nothing else.
    try std.testing.expect(a.worker.media.progress(first) != null and a.worker.media.progress(second) == null);
    try std.testing.expect(a.worker.media.progress(third) != null);
    hub.hold_media.store(false, .release);
    for ([_]u64{ first, second, third }, [_]Text{ "slow", "slow", "other" }) |id, bytes| {
        var action = try a.finish(id);
        defer action.deinit();
        try std.testing.expectEqualStrings(bytes, action.outcome.?.media.bytes);
    }
    try std.testing.expectEqual(2, hub.count("/media/download/"));
}

test "the media cache stays within its bound and evicts the least recently used file" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    const key = try Inbox.CacheKey.fromSession(a.root, &a.session);
    const path = try key.path(".media");
    defer gpa.free(path);
    // Holds two of the files and their headers.
    a.worker.media.cache = try matrix.MediaCache.open(gpa, io, path, .{ .max_bytes = 2500 });
    a.worker.media.cache_opened = true;
    const payload: [1000]u8 = @splat('x');
    var requests: [3]Action.Request = undefined;
    for (&requests) |*request| request.* = .{ .fetch_media = .{ .source = .{ .plain = try .parse(try hub.addMedia(&payload)) } } };
    for ([_]struct { usize, usize }{ .{ 0, 1 }, .{ 1, 2 }, .{ 0, 2 }, .{ 2, 3 }, .{ 0, 3 }, .{ 1, 4 } }) |step| {
        try a.expectOutcome(requests[step[0]], .media);
        try std.testing.expectEqual(step[1], hub.count("/media/download/"));
    }
    try std.testing.expect((try a.worker.media.cache.?.stats(io)).total_bytes <= 2500);
}

test "encrypted messages round trip, survive a restart, and leave no plaintext" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try hub.register(alice, "A");
    try a.start(&hub.server, alice, "A", false);
    defer a.deinit();
    try hub.register(bob, "B");
    try b.start(&hub.server, bob, "B", true);
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    try std.testing.expectEqual(.ready, a.worker.crypto.getStatus());

    const text = "synthetic secret text";
    // The server stores the event, but the answer is lost. The retry uses the same transaction.
    hub.fault = .{ .match = "/send/m.room.encrypted/", .status = "502 Bad Gateway", .after = true };
    try a.sendPatiently(secret_room, text);
    try std.testing.expectEqual(2, hub.count("/send/m.room.encrypted/"));
    try std.testing.expectEqual(1, hub.events.items.len);
    try hub.expectNeverReceived(text);
    try std.testing.expectEqual(0, hub.count("/send/m.room.message/"));
    try a.sync(2);
    {
        var reader = try a.read(secret_room, .all);
        defer reader.deinit(io);
        try std.testing.expectEqual(1, reader.messages.items.len);
        try std.testing.expectEqualStrings(text, reader.messages.items[0].body);
        try std.testing.expectEqual(.synced, reader.messages.items[0].delivery);
    }

    try b.sync(2);
    for (0..2) |_| {
        {
            var reader = try b.read(secret_room, .all);
            defer reader.deinit(io);
            const received = reader.messages.items[0];
            try std.testing.expectEqualStrings(text, received.body);
            try std.testing.expect(received.encrypted and received.decrypted and !received.verified);
            try std.testing.expectEqual(null, received.decrypt_error);
            try std.testing.expect(received.trust_state != .none and received.trust_state != .verified);
        }
        // The second round reads with the store that the first one left.
        b.restart();
        b.worker.startOffline();
        for (0..4000) |_| {
            b.poll();
            if (b.worker.crypto.getStatus() == .ready and !b.worker.isBusy()) break;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
    }
    try std.testing.expect(!try b.diskContains(text));
    const record = (try b.keyring.readCopyAlloc(io, gpa)).?;
    defer gpa.free(record);
    const marker = "\"crypto_passphrase\":\"";
    const passphrase = record[std.mem.find(u8, record, marker).? + marker.len ..][0..64];
    try std.testing.expect(!try b.diskContains(passphrase));
    try hub.expectNeverReceived(passphrase);

    // A refused event fails visibly, and is not sent in another way.
    hub.fault = .{ .match = "/send/m.room.encrypted/", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
    try a.send(secret_room, "refused");
    var reader = try a.read(secret_room, .all);
    defer reader.deinit(io);
    try std.testing.expectEqual(.failed, reader.messages.items[1].delivery);
    try std.testing.expectEqual(1, hub.events.items.len);
}

test "a sync that cannot be saved keeps its position and its room key" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try startAll(&hub, &.{ .{ &a, alice, "A" }, .{ &b, bob, "B" } });
    defer a.deinit();
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);

    // Takes over from the worker of B between two steps.
    var last = b.worker.active_job.sync_poll.cancel(io);
    last.deinit();
    b.worker.active_job = .none;
    try a.send(secret_room, "kept");
    const client = &b.worker.client.?;
    var received = try client.next(.{});
    defer received.deinit(gpa);
    const key = try Inbox.CacheKey.fromSession(b.root, &b.session);
    {
        var db = try key.open(io);
        defer db.close();
        const before = try positionOf(&db);
        defer gpa.free(before);
        const broken = struct {
            fn save(_: *Store, _: std.mem.Allocator, _: matrix.SyncStore.Changes) Store.SaveError!void {
                return error.ReadWriteFailed;
            }
        }.save;
        try std.testing.expectError(error.ReadWriteFailed, b.worker.crypto.commitWith(io, &db, &received.updated, &client.store, broken));
        const after = try positionOf(&db);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    {
        // The machine had the key before the save was tried.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const event = hub.events.items[0].value;
        const raw = try std.json.Stringify.valueAlloc(arena.allocator(), event, .{});
        const decrypted = try b.worker.crypto.decrypt(io, arena.allocator(), secret_room, event.object.get("event_id").?.string, .{ .bytes = raw });
        try std.testing.expect(decrypted == .event);
    }
    client.deinit();
    b.worker.client = null;
    try b.sync(2);
    var reader = try b.read(secret_room, .all);
    defer reader.deinit(io);
    try std.testing.expectEqual(1, reader.messages.items.len);
    try std.testing.expectEqualStrings("kept", reader.messages.items[0].body);
}

fn positionOf(db: *Store) ![]u8 {
    var saved = try db.load(gpa);
    defer saved.deinit();
    return gpa.dupe(u8, saved.next_batch orelse "");
}

test "a locked keyring holds encrypted messages back until it opens" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try hub.register(alice, "A");
    try a.start(&hub.server, alice, "A", true);
    defer a.deinit();
    a.keyring.available = false;
    try a.sync(1);
    try std.testing.expectEqual(.locked, a.worker.crypto.getStatus());
    const text = "synthetic held text";
    try a.send(secret_room, text);
    try a.sync(2);
    try std.testing.expectEqual(.crypto_unavailable, a.worker.outbox_failure.?.kind);
    const path = try a.writeFile("held.png", text);
    defer gpa.free(path);
    _ = try a.expectFailure(.{ .send_media = .{ .room_id = secret_room, .path = path } }, .crypto_unavailable);
    _ = try a.expectFailure(.cross_signing_status, .crypto_unavailable);
    {
        var reader = try a.read(secret_room, .all);
        defer reader.deinit(io);
        try std.testing.expect(reader.messages.items[0].delivery != .failed);
    }
    try std.testing.expectEqual(0, hub.count("/send/"));
    try std.testing.expectEqual(0, hub.count("/v3/upload"));

    a.keyring.available = true;
    a.worker.retry();
    try a.sync(3);
    try std.testing.expectEqual(.ready, a.worker.crypto.getStatus());
    try std.testing.expect(a.worker.outbox_failure == null);
    try std.testing.expectEqual(1, hub.count("/send/m.room.encrypted/"));
    try std.testing.expectEqual(0, hub.count("/send/m.room.message/"));
    try hub.expectNeverReceived(text);
}

test "two users verify each other with emojis, and can cancel a room verification" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try startAll(&hub, &.{ .{ &a, alice, "A" }, .{ &b, bob, "B" } });
    defer a.deinit();
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    for ([_]*Party{ &a, &b }) |party| {
        try party.expectOutcome(.{ .bootstrap_cross_signing = .{} }, .done);
        var status = try party.act(.cross_signing_status);
        defer status.deinit();
        try std.testing.expect(status.outcome.?.cross_signing.is_complete);
    }
    for ([_]*Party{ &a, &b, &a }) |party| try party.sync(2);

    const flow = blk: {
        var action = try a.act(.{ .request_verification = .{ .user_id = bob, .device_id = "B" } });
        defer action.deinit();
        break :blk try gpa.dupe(u8, action.outcome.?.verification.flow_id);
    };
    defer gpa.free(flow);
    try b.sync(2);
    try std.testing.expectEqual(.received, (try b.verification()).phase);
    try b.expectOutcome(.{ .verification_action = .{ .user_id = alice, .flow_id = flow, .action = .accept_request } }, .done);
    try a.sync(2);
    try std.testing.expectEqual(.ready, (try a.verification()).phase);
    try a.expectOutcome(.{ .verification_action = .{ .user_id = bob, .flow_id = flow, .action = .start_sas } }, .done);
    try b.sync(2);
    try std.testing.expectEqual(.start_received, (try b.verification()).phase);
    try b.expectOutcome(.{ .verification_action = .{ .user_id = alice, .flow_id = flow, .action = .accept_sas } }, .done);
    for ([_]*Party{ &a, &b, &a, &b }) |party| try party.sync(2);
    const shown = try a.verification();
    try std.testing.expectEqual(.keys_exchanged, shown.phase);
    const other = try b.verification();
    for (shown.emojis.?, other.emojis.?) |mine, theirs| try std.testing.expectEqualStrings(mine.symbol, theirs.symbol);
    try std.testing.expectEqual(shown.decimals.?, other.decimals.?);
    try a.expectOutcome(.{ .verification_action = .{ .user_id = bob, .flow_id = flow, .action = .confirm } }, .done);
    try b.expectOutcome(.{ .verification_action = .{ .user_id = alice, .flow_id = flow, .action = .confirm } }, .done);
    for ([_]*Party{ &a, &b, &a, &b, &a, &b }) |party| try party.sync(2);
    try std.testing.expectEqual(.done, (try a.verification()).phase);
    try std.testing.expectEqual(.done, (try b.verification()).phase);
    // The finished flow takes no further step.
    _ = try a.expectFailure(.{ .verification_action = .{ .user_id = bob, .flow_id = "unknown", .action = .confirm } }, .invalid_state);

    {
        var identity = try b.act(.{ .user_identity = .{ .user_id = alice } });
        defer identity.deinit();
        try std.testing.expect(identity.outcome.?.identity.?.is_verified);
        var devices = try b.act(.{ .user_devices = .{ .user_id = alice } });
        defer devices.deinit();
        try std.testing.expect(devices.outcome.?.devices[0].is_verified);
    }
    try a.send(secret_room, "trusted");
    try b.sync(2);
    {
        var reader = try b.read(secret_room, .all);
        defer reader.deinit(io);
        try std.testing.expectEqualStrings("trusted", reader.messages.items[0].body);
        try std.testing.expectEqual(.verified, reader.messages.items[0].trust_state);
        try std.testing.expect(reader.messages.items[0].verified);
    }
    try b.expectOutcome(.{ .set_device_trust = .{ .user_id = alice, .device_id = "A", .trust = .blacklisted } }, .done);
    {
        var devices = try b.act(.{ .user_devices = .{ .user_id = alice } });
        defer devices.deinit();
        try std.testing.expectEqual(.blacklisted, devices.outcome.?.devices[0].local_trust);
    }
    // A blacklisted device gets no room key, and could not read the answer below.
    try b.expectOutcome(.{ .set_device_trust = .{ .user_id = alice, .device_id = "A", .trust = .unset } }, .done);

    const room_flow = blk: {
        var action = try a.act(.{ .request_room_verification = .{ .user_id = bob, .room_id = secret_room } });
        defer action.deinit();
        break :blk try gpa.dupe(u8, action.outcome.?.verification.flow_id);
    };
    defer gpa.free(room_flow);
    try b.sync(2);
    const received = try b.verification();
    try std.testing.expectEqualStrings(room_flow, received.flow_id);
    try std.testing.expectEqualStrings(secret_room, received.room_id.?);
    try b.expectOutcome(.{ .verification_action = .{ .user_id = alice, .flow_id = room_flow, .action = .cancel } }, .done);
    try a.sync(2);
    const canceled = try a.verification();
    try std.testing.expectEqual(.cancelled, canceled.phase);
    try std.testing.expect(!canceled.cancel_info.?.cancelled_by_us);
}

test "a QR code verifies both users, and one with wrong keys cancels for both" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try startAll(&hub, &.{ .{ &a, alice, "A" }, .{ &b, bob, "B" } });
    defer a.deinit();
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    for ([_]*Party{ &a, &b }) |party| try party.expectOutcome(.{ .bootstrap_cross_signing = .{} }, .done);
    for ([_]*Party{ &a, &b, &a }) |party| try party.sync(2);

    for ([_]bool{ false, true }) |is_right| {
        const flow = blk: {
            var action = try a.act(.{ .request_verification = .{ .user_id = bob, .device_id = "B" } });
            defer action.deinit();
            break :blk try gpa.dupe(u8, action.outcome.?.verification.flow_id);
        };
        defer gpa.free(flow);
        try b.sync(2);
        try b.expectOutcome(.{ .verification_action = .{ .user_id = alice, .flow_id = flow, .action = .accept_request } }, .done);
        try a.sync(2);
        for ([_]*Party{ &a, &b }) |party| {
            const ready = try party.verification();
            try std.testing.expectEqual(.ready, ready.phase);
            try std.testing.expect(ready.can_show_qr and ready.can_scan_qr);
        }
        const payload = blk: {
            var action = try a.act(.{ .verification_qr = .{ .user_id = bob, .flow_id = flow } });
            defer action.deinit();
            break :blk try gpa.dupe(u8, action.outcome.?.qr_payload);
        };
        defer gpa.free(payload);
        // What is not a code changes nothing.
        _ = try b.expectFailure(.{ .scan_verification_qr = .{ .user_id = alice, .flow_id = flow, .payload = "MATRIX synthetic" } }, .invalid_request);
        try std.testing.expectEqual(.ready, (try b.verification()).phase);
        if (!is_right) {
            // The first key is after the prefix, the version, the mode and the flow ID.
            // The other key takes its place, as changed bytes may be no key at all.
            const keys = payload["MATRIX".len + 4 + flow.len ..];
            @memcpy(keys[0..32], keys[32..64]);
            _ = try b.expectFailure(.{ .scan_verification_qr = .{ .user_id = alice, .flow_id = flow, .payload = payload } }, .key_mismatch);
            try a.sync(2);
            for ([_]*Party{ &a, &b }) |party| {
                const over = try party.verification();
                try std.testing.expectEqual(.cancelled, over.phase);
                try std.testing.expectEqualStrings("m.key_mismatch", over.cancel_info.?.code);
            }
            continue;
        }
        try b.expectOutcome(.{ .scan_verification_qr = .{ .user_id = alice, .flow_id = flow, .payload = payload } }, .done);
        try std.testing.expectEqual(.qr_reciprocated, (try b.verification()).phase);
        try a.sync(2);
        try std.testing.expectEqual(.qr_scanned, (try a.verification()).phase);
        try a.expectOutcome(.{ .verification_action = .{ .user_id = bob, .flow_id = flow, .action = .confirm_scanning } }, .done);
        for ([_]*Party{ &b, &a, &b, &a }) |party| try party.sync(2);
        for ([_]*Party{ &a, &b }) |party| try std.testing.expectEqual(.done, (try party.verification()).phase);
    }
    for ([_]struct { *Party, Text }{ .{ &a, bob }, .{ &b, alice } }) |case| {
        var identity = try case[0].act(.{ .user_identity = .{ .user_id = case[1] } });
        defer identity.deinit();
        try std.testing.expect(identity.outcome.?.identity.?.is_verified);
    }
}

test "an identity is replaced only with the account password" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    try a.expectOutcome(.{ .bootstrap_cross_signing = .{} }, .done);
    for ([_]struct { ?Text, bool }{ .{ null, false }, .{ "wrong-password", true } }) |attempt| {
        var action = try a.act(.{ .bootstrap_cross_signing = .{ .reset = true, .password = attempt[0] } });
        defer action.deinit();
        try std.testing.expectEqual(attempt[1], action.outcome.?.password_required.wrong_password);
        // The password does not come back to the UI.
        if (action.request.bootstrap_cross_signing.password) |password| try std.testing.expect(std.mem.allEqual(u8, password, 0));
    }
    try a.expectOutcome(.{ .bootstrap_cross_signing = .{ .reset = true, .password = hub.password } }, .done);
    try std.testing.expect(!try a.diskContains(hub.password));
}

test "a new device recovers history from the backup or a key file, and notices a replaced backup" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var first: Party = undefined;
    var second: Party = undefined;
    var third: Party = undefined;
    try startAll(&hub, &.{.{ &first, alice, "A1" }});
    defer first.deinit();
    try first.sync(1);
    try first.expectOutcome(.{ .bootstrap_cross_signing = .{} }, .done);
    try first.send(secret_room, "old message");

    _ = try first.expectFailure(.{ .recover = .{ .recovery_key = "unused" } }, .wrong_recovery_key);
    const recovery_key = blk: {
        var action = try first.act(.{ .enable_backup = .{} });
        defer action.deinit();
        try std.testing.expectEqualStrings("1", action.outcome.?.backup_enabled.version);
        break :blk try gpa.dupe(u8, action.outcome.?.backup_enabled.recovery_key.?);
    };
    defer gpa.free(recovery_key);
    try first.sync(2);
    try first.expectOutcome(.back_up_room_keys, .done);
    {
        var action = try first.act(.backup_status);
        defer action.deinit();
        const status = action.outcome.?.backup;
        try std.testing.expectEqualStrings("1", status.version.?);
        try std.testing.expectEqualStrings("1", status.server_version.?);
        try std.testing.expect(status.total == 1 and status.backed_up == 1 and !status.replaced);
    }
    const file = try std.fs.path.join(gpa, &.{ first.root, "keys.txt" });
    defer gpa.free(file);
    const passphrase = "synthetic file passphrase";
    try first.expectOutcome(.{ .export_room_keys = .{ .path = file, .passphrase = passphrase } }, .done);
    try std.testing.expect(!try first.diskContains(passphrase));
    for ([_]Text{ recovery_key, passphrase, "old message" }) |secret| try hub.expectNeverReceived(secret);

    try startAll(&hub, &.{ .{ &second, alice, "A2" }, .{ &third, alice, "A3" } });
    defer second.deinit();
    defer third.deinit();
    for ([_]*Party{ &second, &third }) |party| {
        try party.sync(2);
        var reader = try party.read(secret_room, .all);
        defer reader.deinit(io);
        const locked = reader.messages.items[0];
        try std.testing.expect(locked.encrypted and !locked.decrypted);
        try std.testing.expectEqual(.undecryptable, locked.decrypt_error.?);
        try std.testing.expectEqualStrings("Encrypted message", locked.body);
    }
    try second.expectOutcome(.{ .enable_backup = .{} }, .secret_storage_exists);
    const wrong = try gpa.dupe(u8, recovery_key);
    defer gpa.free(wrong);
    wrong[wrong.len - 1] = if (wrong[wrong.len - 1] == 'a') 'b' else 'a';
    _ = try second.expectFailure(.{ .recover = .{ .recovery_key = wrong } }, .wrong_recovery_key);
    {
        var action = try second.act(.{ .recover = .{ .recovery_key = recovery_key } });
        defer action.deinit();
        const recovered = action.outcome.?.recovered;
        try std.testing.expectEqual(.recovered, recovered.backup);
        try std.testing.expectEqual(.recovered, recovered.cross_signing);
        try std.testing.expectEqual(1, recovered.keys.imported);
        try std.testing.expect(std.mem.allEqual(u8, action.request.recover.recovery_key, 0));
    }
    _ = try third.expectFailure(.{ .import_room_keys = .{ .path = file, .passphrase = "wrong" } }, .wrong_recovery_key);
    try third.expectOutcome(.{ .import_room_keys = .{ .path = file, .passphrase = passphrase } }, .imported);
    for ([_]*Party{ &second, &third }) |party| {
        var reader = try party.read(secret_room, .all);
        defer reader.deinit(io);
        try std.testing.expectEqualStrings("old message", reader.messages.items[0].body);
        // Such keys do not prove who sent the message.
        try std.testing.expect(!reader.messages.items[0].verified);
        try std.testing.expect(!try party.diskContains(recovery_key));
    }

    try second.expectOutcome(.{ .enable_backup = .{ .replace = true } }, .backup_enabled);
    try first.send(secret_room, "new message");
    try first.sync(2);
    var action = try first.act(.backup_status);
    defer action.deinit();
    try std.testing.expect(action.outcome.?.backup.replaced);
    try std.testing.expectEqual(null, action.outcome.?.backup.version);
    try std.testing.expectEqualStrings("2", action.outcome.?.backup.server_version.?);
}

test "encrypted media reaches the server and the disk only as ciphertext" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try startAll(&hub, &.{ .{ &a, alice, "A" }, .{ &b, bob, "B" } });
    defer a.deinit();
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    const bytes = "synthetic private picture";
    const path = try a.writeFile("private-name.png", bytes);
    defer gpa.free(path);
    const upload: Action.Request = .{ .send_media = .{ .room_id = secret_room, .path = path, .msgtype = .image, .content_type = "image/png" } };
    for (0..2) |_| try a.expectOutcome(upload, .sent);
    for ([_]Text{ bytes, "private-name" }) |secret| try hub.expectNeverReceived(secret);
    try std.testing.expectEqual(0, hub.count("/send/m.room.message/"));
    // The second file changes on the server.
    const changed = try hub.arena.allocator().dupe(u8, hub.media.items[1].bytes);
    changed[0] ^= 1;
    hub.media.items[1].bytes = changed;

    try b.sync(2);
    var reader = try b.read(secret_room, .media);
    defer reader.deinit(io);
    try std.testing.expectEqual(2, reader.messages.items.len);
    const media = reader.messages.items[0].media.?;
    try std.testing.expect(media.source == .encrypted);
    try std.testing.expectEqualStrings("private-name.png", media.body);
    for (0..2) |_| {
        var fetched = try b.act(.{ .fetch_media = .{ .source = media.source, .content_type = "image/png" } });
        defer fetched.deinit();
        try std.testing.expectEqualStrings(bytes, fetched.outcome.?.media.bytes);
    }
    try std.testing.expectEqual(1, hub.count("/media/download/"));
    _ = try b.expectFailure(.{ .fetch_thumbnail = .{ .content = media, .width = 32, .height = 32 } }, .no_thumbnail);
    try std.testing.expect(!try b.diskContains(bytes));

    const target = try std.fs.path.join(gpa, &.{ b.root, "saved.png" });
    defer gpa.free(target);
    const damaged = reader.messages.items[1].media.?.source;
    _ = try b.expectFailure(.{ .fetch_media = .{ .source = damaged } }, .hash_mismatch);
    _ = try b.expectFailure(.{ .save_media = .{ .source = damaged, .path = target } }, .hash_mismatch);
    try std.testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "saved.png", .{}));
    try std.testing.expect(!try b.diskContains(bytes[1..]));
    try b.expectOutcome(.{ .save_media = .{ .source = media.source, .path = target } }, .done);
    try std.testing.expect(try b.diskContains(bytes));
}

test "the cover of a video goes out with it, encrypted if the room is, and is not worth a failure" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    var pixels: [4 * 6 * 4]u8 = @splat(0x7f);
    const cover = try @import("nanoui").ui.png.encode(gpa, .{ .bytes = &pixels, .width = 6, .height = 4 });
    defer gpa.free(cover);
    const bytes = "synthetic video";
    var sync: usize = 2;
    for ([_]Text{ plain_room, secret_room }) |room| for ([_]bool{ true, false }) |is_accepted| {
        const is_secret = room.ptr == secret_room.ptr;
        if (is_secret and !Crypto.enabled) continue;
        const first = hub.media.items.len;
        // The video still fits.
        hub.max_upload = if (is_accepted) 1 << 20 else bytes.len;
        try a.expectOutcome(.{ .send_media = .{ .room_id = room, .path = "film.mp4", .bytes = bytes, .msgtype = .video, .content_type = "video/mp4", .width = 60, .height = 40, .duration_ms = 1500, .cover = cover } }, .sent);
        try std.testing.expectEqual(@as(usize, if (is_accepted) 2 else 1), hub.media.items.len - first);
        try a.sync(sync);
        sync += 1;
        var reader = try a.read(room, .media);
        defer reader.deinit(io);
        const info = reader.messages.items[reader.messages.items.len - 1].media.?.info.?;
        try std.testing.expectEqual(1500, info.duration);
        try std.testing.expectEqual(is_accepted, info.thumbnail_source != null);
        if (!is_accepted) continue;
        try std.testing.expectEqual([3]?u64{ 6, 4, cover.len }, .{ info.thumbnail_info.?.w, info.thumbnail_info.?.h, info.thumbnail_info.?.size });
        try std.testing.expectEqual(is_secret, info.thumbnail_source.? == .encrypted);
        try std.testing.expectEqual(!is_secret, std.mem.eql(u8, cover, hub.media.items[first + 1].bytes));
        var fetched = try a.act(.{ .fetch_media = .{ .source = switch (info.thumbnail_source.?) {
            .plain => |uri| .{ .plain = uri },
            .encrypted => |file| .{ .encrypted = file },
        } } });
        defer fetched.deinit();
        try std.testing.expectEqualStrings(cover, fetched.outcome.?.media.bytes);
    };
}

test "a picture without a file is uploaded encrypted from memory, and stays off the disk" {
    if (!Crypto.enabled) return error.SkipZigTest;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    const bytes = "synthetic pasted picture";
    try a.expectOutcome(.{ .send_media = .{ .room_id = secret_room, .path = "image.png", .bytes = bytes, .msgtype = .image, .content_type = "image/png" } }, .sent);
    try std.testing.expectEqual(1, hub.media.items.len);
    try std.testing.expectEqual(bytes.len, hub.media.items[0].bytes.len);
    try hub.expectNeverReceived(bytes);
    try std.testing.expect(!try a.diskContains(bytes));
}

test "a picture that claims a huge size costs little memory, on either thread" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    // 35 bytes that claim 8000 x 8000 points, which are 256 MB.
    const hostile = "GIF89a\x40\x1f\x40\x1f\x80\x00\x00\x00\x00\x00\xff\xff\xff\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b";
    try std.testing.expectEqual(35, hostile.len);
    const pixels = try gpa.alloc(u8, 340 * 340 * 4);
    defer gpa.free(pixels);
    @memset(pixels, 0x7f);
    const large = try @import("nanoui").ui.png.encode(gpa, .{ .bytes = pixels, .width = 340, .height = 340 });
    defer gpa.free(large);
    for ([_]Text{ hostile, large }, [_]bool{ false, true }) |bytes, shows| {
        const uri = try hub.addMedia(bytes);
        var done = try a.act(.{ .fetch_thumbnail = .{ .content = .{ .msgtype = .image, .body = "", .source = .{ .plain = try .parse(uri) } }, .width = 96, .height = 96, .still = 96 } });
        defer done.deinit();
        if (shows) try std.testing.expectEqual(96, done.outcome.?.still.width) else try std.testing.expectEqual(.no_thumbnail, done.outcome.?.failed.kind);
        // The view frees what comes with the action.
        try std.testing.expect(done.arena.queryCapacity() < 256 * 1024);
    }
}

test "a room that became encrypted takes no plaintext media, even before the next sync" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    hub.rooms.items[1].encrypted = true;
    const path = try a.writeFile("photo.png", "must stay here");
    defer gpa.free(path);
    const request: Action.Request = .{ .send_media = .{ .room_id = plain_room, .path = path } };
    if (!Crypto.enabled) _ = try a.expectFailure(request, .crypto_disabled) else try a.expectOutcome(request, .sent);
    hub.fault = .{ .match = "/state/m.room.encryption", .status = "500 Internal Server Error" };
    _ = try a.expectFailure(request, .encryption_unknown);
    try hub.expectNeverReceived("must stay here");
    try std.testing.expectEqual(0, hub.count("/send/m.room.message/"));
}

test "Inbox extracts live members, joined count, pinned event IDs, and ephemeral typing excluding self" {
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *TestServer, target: []const u8, _: []const u8, _: []const u8) TestServer.Reply {
            if (!std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{ .status = "404 Not Found", .body = "{}" };
            }
            if (s.mode.load(.acquire) == 0) {
                return .{
                    .status = "200 OK",
                    .body =
                    \\{"next_batch":"t1","rooms":{"join":{"!r:matrix.test":{"summary":{"m.joined_member_count":5},"state_after":{"events":[
                    \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n","origin_server_ts":1,"content":{"name":"Ops"}},
                    \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$ma","origin_server_ts":2,"content":{"membership":"join","displayname":"Alice"}},
                    \\{"type":"m.room.member","state_key":"@bob:matrix.test","sender":"@bob:matrix.test","event_id":"$mb","origin_server_ts":3,"content":{"membership":"join","displayname":"Bob"}},
                    \\{"type":"m.room.member","state_key":"@gone:matrix.test","sender":"@gone:matrix.test","event_id":"$mg","origin_server_ts":4,"content":{"membership":"leave","displayname":"Gone"}},
                    \\{"type":"m.room.pinned_events","state_key":"","sender":"@alice:matrix.test","event_id":"$pin","origin_server_ts":5,"content":{"pinned":["$ev1","$ev2"]}}
                    \\]},"ephemeral":{"events":[{"type":"m.typing","content":{"user_ids":["@alice:matrix.test","@bob:matrix.test"]}}]}}}}}
                    ,
                };
            }
            return .{
                .status = "200 OK",
                .body =
                \\{"next_batch":"t2","rooms":{"join":{"!r:matrix.test":{"ephemeral":{"events":[{"type":"m.typing","content":{"user_ids":[]}}]}}}}}
                ,
            };
        }
    }.handle);
    defer server.deinit();

    var p: Party = undefined;
    try p.start(&server, alice, "D1", false);
    defer p.deinit();

    try p.sync(1);
    try std.testing.expectEqual(@as(usize, 1), p.worker.rooms.items.len);
    const room = p.worker.rooms.items[0];
    try std.testing.expectEqual(@as(u64, 5), room.joined_member_count);
    try std.testing.expectEqual(@as(usize, 2), room.members.len);
    try std.testing.expectEqualStrings("@alice:matrix.test", room.members[0].user_id);
    try std.testing.expectEqualStrings("Bob", room.members[1].display_name.?);
    try std.testing.expectEqual(@as(usize, 2), room.pinned_event_ids.len);
    try std.testing.expectEqualStrings("$ev1", room.pinned_event_ids[0]);
    try std.testing.expectEqualStrings("$ev2", room.pinned_event_ids[1]);

    const typing1 = p.worker.roomTyping("!r:matrix.test");
    try std.testing.expectEqual(@as(usize, 1), typing1.len);
    try std.testing.expectEqualStrings("@bob:matrix.test", typing1[0]);

    // Gate the empty typing response so a fast second sync cannot overwrite `typing1` before we read it.
    server.mode.store(1, .release);
    for (0..4) |_| {
        try p.sync(1);
        if (p.worker.roomTyping("!r:matrix.test").len == 0) break;
    }
    try std.testing.expectEqual(@as(usize, 0), p.worker.roomTyping("!r:matrix.test").len);
}

test "Inbox.Reader reconciles M9 replies, edits, redactions, reactions, and threads" {
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *TestServer, target: []const u8, _: []const u8, _: []const u8) TestServer.Reply {
            if (!std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{ .status = "404 Not Found", .body = "{}" };
            }
            const step = s.sync_calls.fetchAdd(1, .monotonic);
            if (step == 0) {
                return .{
                    .status = "200 OK",
                    .body =
                    \\{"next_batch":"rel1","rooms":{"join":{"!rel:matrix.test":{"state_after":{"events":[
                    \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n","origin_server_ts":1000,"content":{"name":"Relations"}}
                    \\]},"timeline":{"events":[
                    \\{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1700000100000,"content":{"msgtype":"m.text","body":"Original draft"}},
                    \\{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$e1","origin_server_ts":1700000110000,"content":{"msgtype":"m.text","body":"* Revised message","m.new_content":{"msgtype":"m.text","body":"Revised message"},"m.relates_to":{"rel_type":"m.replace","event_id":"$m1"}}},
                    \\{"type":"m.reaction","sender":"@alice:matrix.test","event_id":"$rx1","origin_server_ts":1700000115000,"content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$m1","key":"👍"}}},
                    \\{"type":"m.reaction","sender":"@bob:matrix.test","event_id":"$rx2","origin_server_ts":1700000116000,"content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$m1","key":"👍"}}},
                    \\{"type":"m.reaction","sender":"@bob:matrix.test","event_id":"$rx3","origin_server_ts":1700000117000,"content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$m1","key":"🚀"}}},
                    \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$r1","origin_server_ts":1700000120000,"content":{"msgtype":"m.text","body":"Agree with this","m.relates_to":{"m.in_reply_to":{"event_id":"$m1"}}}},
                    \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$m2","origin_server_ts":1700000130000,"content":{"msgtype":"m.text","body":"Secret mistake"}},
                    \\{"type":"m.room.redaction","sender":"@bob:matrix.test","event_id":"$red1","origin_server_ts":1700000140000,"content":{"redacts":"$m2"}},
                    \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$t1","origin_server_ts":1700000150000,"content":{"msgtype":"m.text","body":"First thread reply","m.relates_to":{"rel_type":"m.thread","event_id":"$m1","is_falling_back":true,"m.in_reply_to":{"event_id":"$m1"}}}},
                    \\{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$t2","origin_server_ts":1700000160000,"content":{"msgtype":"m.text","body":"Follow-up in thread","m.relates_to":{"rel_type":"m.thread","event_id":"$m1","is_falling_back":false,"m.in_reply_to":{"event_id":"$t1"}}}}
                    \\]}}}}}
                    ,
                };
            }
            return .{ .status = "200 OK", .body = "{\"next_batch\":\"rel2\"}" };
        }
    }.handle);
    defer server.deinit();

    var p: Party = undefined;
    try p.start(&server, alice, "D1", false);
    defer p.deinit();

    try p.sync(1);
    var reader = try p.read("!rel:matrix.test", .all);
    defer reader.deinit(io);
    const msgs = reader.messages.items;
    // Expect 5 visible/thread message events: $m1 (edited), $r1 (reply), $m2 (redacted), $t1, $t2.
    // Edit ($e1), reactions ($rx1..3), and redaction ($red1) are folded onto their targets.
    try std.testing.expectEqual(@as(usize, 5), msgs.len);

    // $m1: edited body, reactions sorted by count desc, thread_reply_count == 2
    try std.testing.expectEqualStrings("$m1", msgs[0].event_id.?);
    try std.testing.expectEqualStrings("Revised message", msgs[0].body);
    try std.testing.expect(msgs[0].edited);
    try std.testing.expect(!msgs[0].redacted);
    try std.testing.expectEqual(@as(usize, 2), msgs[0].thread_reply_count);
    try std.testing.expectEqual(@as(usize, 2), msgs[0].reactions.len);
    try std.testing.expectEqualStrings("👍", msgs[0].reactions[0].key);
    try std.testing.expectEqual(@as(usize, 2), msgs[0].reactions[0].count);
    try std.testing.expect(msgs[0].reactions[0].reacted_by_me);
    try std.testing.expectEqualStrings("🚀", msgs[0].reactions[1].key);
    try std.testing.expectEqual(@as(usize, 1), msgs[0].reactions[1].count);
    try std.testing.expect(!msgs[0].reactions[1].reacted_by_me);

    // $r1: reply preview reflects edited body of $m1
    try std.testing.expectEqualStrings("$r1", msgs[1].event_id.?);
    try std.testing.expect(msgs[1].reply_to != null);
    try std.testing.expectEqualStrings("$m1", msgs[1].reply_to.?.event_id);
    try std.testing.expectEqualStrings("Revised message", msgs[1].reply_to.?.body.?);

    // $m2: redacted message replaced with placeholder
    try std.testing.expectEqualStrings("$m2", msgs[2].event_id.?);
    try std.testing.expect(msgs[2].redacted);
    try std.testing.expectEqualStrings("Message deleted", msgs[2].body);

    // $t1: thread reply with fallback reply stripped
    try std.testing.expectEqualStrings("$t1", msgs[3].event_id.?);
    try std.testing.expectEqualStrings("$m1", msgs[3].thread_root_id.?);
    try std.testing.expect(msgs[3].reply_to == null);

    // $t2: thread reply with genuine nested reply to $t1
    try std.testing.expectEqualStrings("$t2", msgs[4].event_id.?);
    try std.testing.expectEqualStrings("$m1", msgs[4].thread_root_id.?);
    try std.testing.expect(msgs[4].reply_to != null);
    try std.testing.expectEqualStrings("$t1", msgs[4].reply_to.?.event_id);
    try std.testing.expectEqualStrings("First thread reply", msgs[4].reply_to.?.body.?);
}

test "invites come from stripped state and survive a restart from the cache" {
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *TestServer, target: Text, _: Text, _: Text) TestServer.Reply {
            if (std.mem.find(u8, target, "/sync") == null) return .{ .status = "404 Not Found", .body = "{}" };
            return .{ .status = "200 OK", .body =
            \\{"next_batch":"i1","rooms":{"invite":{
            \\"!dm:matrix.test":{"invite_state":{"events":[
            \\{"type":"m.room.encryption","state_key":"","sender":"@bob:matrix.test","content":{"algorithm":"m.megolm.v1.aes-sha2"}},
            \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@bob:matrix.test","content":{"membership":"invite","is_direct":true}}]}},
            \\"!space:matrix.test":{"invite_state":{"events":[
            \\{"type":"m.room.create","state_key":"","sender":"@bob:matrix.test","content":{"type":"m.space"}},
            \\{"type":"m.room.name","state_key":"","sender":"@bob:matrix.test","content":{"name":"Team"}}]}}}}}
            };
        }
    }.handle);
    defer server.deinit();

    var p: Party = undefined;
    try p.start(&server, alice, "D1", false);
    defer p.deinit();

    try p.sync(1);
    for (0..2) |pass| {
        if (pass == 1) {
            p.restart();
            p.worker.startOffline();
            for (0..4000) |_| {
                p.poll();
                if (p.worker.loaded) break;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
        }
        try std.testing.expectEqual(@as(usize, 0), p.worker.rooms.items.len);
        const invites = p.worker.rooms.invites;
        try std.testing.expectEqual(@as(usize, 2), invites.len);
        const dm, const space = if (std.mem.eql(u8, invites[0].room_id, "!dm:matrix.test")) .{ invites[0], invites[1] } else .{ invites[1], invites[0] };
        try std.testing.expectEqualStrings("bob", dm.title);
        try std.testing.expectEqualStrings(bob, dm.inviter.?);
        try std.testing.expect(dm.is_direct and dm.encrypted and !dm.is_space);
        try std.testing.expectEqualStrings("Team", space.title);
        try std.testing.expect(space.inviter == null);
        try std.testing.expect(!space.is_direct and !space.encrypted and space.is_space);
    }
}

/// The body of the request that stored event `index`, and its type.
fn expectEvent(hub: *TestHomeserver, index: usize, kind: Text, content: Text) !void {
    const event = hub.events.items[index].value.object;
    try std.testing.expectEqualStrings(kind, event.get("type").?.string);
    const actual = try std.json.Stringify.valueAlloc(gpa, event.get("content").?, .{});
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(content, actual);
}

fn relation(room: Text, kind: Action.Relations.Kind, body: Text) Action.Request {
    return .{ .send_relation = .{ .room_id = room, .kind = kind, .body = body } };
}

/// Fails once after the server stored the event, then retries the same action.
fn loseAnswerAndRetry(party: *Party, hub: *TestHomeserver, request: Action.Request, match: Text) !void {
    hub.fault = .{ .match = match, .status = "502 Bad Gateway", .after = true };
    const failed = try party.act(request);
    try std.testing.expect(failed.outcome.? == .failed and failed.outcome.?.failed.retryable);
    try std.testing.expect(party.worker.retryAction(failed));
    var sent = try party.finish(failed.id);
    defer sent.deinit();
    try std.testing.expect(sent.outcome.? == .sent);
}

const reply_to_bob: Action.Relations.Kind = .{ .reply = .{ .event_id = "$event0", .sender = bob } };

test "a plain room gets each relation and a redaction with exact content, once, across retries" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    try hub.receiveMessage(plain_room, bob, "{\"msgtype\":\"m.text\",\"body\":\"root\"}");

    try loseAnswerAndRetry(&a, &hub, relation(plain_room, reply_to_bob, "re"), "/send/m.room.message/");
    try std.testing.expectEqual(2, hub.count("/send/m.room.message/"));
    try std.testing.expectEqual(2, hub.events.items.len);
    try expectEvent(&hub, 1, "m.room.message", "{\"msgtype\":\"m.text\",\"body\":\"re\",\"m.mentions\":{\"user_ids\":[\"@bob:matrix.test\"]},\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$event0\"}}}");

    // An expired token is refreshed, and the transaction stays.
    hub.fault = .{ .match = "/send/m.reaction/", .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
    try a.expectOutcome(relation(plain_room, .{ .reaction = .{ .event_id = "$event0", .key = "👍" } }, ""), .sent);
    try std.testing.expectEqual(2, hub.count("/send/m.reaction/"));
    try expectEvent(&hub, 2, "m.reaction", "{\"m.relates_to\":{\"rel_type\":\"m.annotation\",\"event_id\":\"$event0\",\"key\":\"👍\"}}");

    try a.expectOutcome(relation(plain_room, .{ .edit = .{ .event_id = "$event1", .msgtype = "m.text" } }, "re!"), .sent);
    try expectEvent(&hub, 3, "m.room.message", "{\"msgtype\":\"m.text\",\"body\":\"* re!\",\"m.mentions\":{},\"m.new_content\":{\"msgtype\":\"m.text\",\"body\":\"re!\",\"m.mentions\":{}},\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$event1\"}}");
    try a.expectOutcome(relation(plain_room, .{ .thread = .{ .root = "$event0", .latest = "$event0" } }, "in thread"), .sent);
    try a.sync(2);
    {
        var reader = try a.read(plain_room, .all);
        defer reader.deinit(io);
        const items = reader.messages.items;
        try std.testing.expectEqual(3, items.len);
        try std.testing.expectEqualStrings("m.text", items[0].msgtype.?);
        try std.testing.expectEqualStrings("$event2", items[0].reactions[0].own_event_id.?);
        try std.testing.expectEqualStrings("re!", items[1].body);
        try std.testing.expect(items[1].edited);
        try std.testing.expectEqualStrings("$event0", items[2].thread_root_id.?);
        try std.testing.expectEqual(1, items[0].thread_reply_count);
    }

    try loseAnswerAndRetry(&a, &hub, .{ .redact_event = .{ .room_id = plain_room, .event_id = "$event2" } }, "/redact/");
    try std.testing.expectEqual(2, hub.count("/redact/%24event2/"));
    try std.testing.expectEqual(6, hub.events.items.len);
    try a.sync(2);
    var reader = try a.read(plain_room, .all);
    defer reader.deinit(io);
    try std.testing.expectEqual(0, reader.messages.items[0].reactions.len);
}

test "a text message carries its formatting and mentions, and none that it lacks" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    try a.send(plain_room, "**hi** @bob:matrix.test");
    try expectEvent(&hub, 0, "m.room.message", "{\"msgtype\":\"m.text\",\"body\":\"**hi** @bob:matrix.test\",\"format\":\"org.matrix.custom.html\",\"formatted_body\":\"<p><strong>hi</strong> <a href=\\\"https://matrix.to/#/@bob:matrix.test\\\">@bob:matrix.test</a></p>\",\"m.mentions\":{\"user_ids\":[\"@bob:matrix.test\"]}}");
    try a.send(plain_room, "hi bob");
    try expectEvent(&hub, 1, "m.room.message", "{\"msgtype\":\"m.text\",\"body\":\"hi bob\",\"m.mentions\":{}}");
}

test "relations never reach a room as plaintext when it is encrypted or its state is unknown" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);

    hub.fault = .{ .match = "/state/m.room.encryption", .status = "500 Internal Server Error", .count = 2 };
    const unknown = relation(plain_room, reply_to_bob, "must stay here");
    var action = try a.act(unknown);
    defer action.deinit();
    try std.testing.expect(action.outcome.? == .failed);
    try std.testing.expectEqual(0, hub.count("/send/"));
    hub.fault = null;

    if (!Crypto.enabled) {
        _ = try a.expectFailure(relation(secret_room, reply_to_bob, "must stay here"), .encrypted_room);
        try std.testing.expectEqual(0, hub.count("/send/"));
    }
    // A redaction carries no content, so both kinds of room take it.
    try a.expectOutcome(.{ .redact_event = .{ .room_id = secret_room, .event_id = "$event0" } }, .sent);
    try hub.expectNeverReceived("must stay here");

    // The room became encrypted, and the next sync has not said so.
    hub.rooms.items[1].encrypted = true;
    if (!Crypto.enabled) _ = try a.expectFailure(unknown, .encrypted_room) else try a.expectOutcome(unknown, .sent);
    try hub.expectNeverReceived("must stay here");
    try std.testing.expectEqual(0, hub.count("/send/m.room.message/"));
}

test "relations of an encrypted room are sent encrypted, once, and reconciled after decryption" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try startAll(&hub, &.{ .{ &a, alice, "A" }, .{ &b, bob, "B" } });
    defer a.deinit();
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    try a.send(secret_room, "secret root");

    const root: Action.Relations.Target = .{ .event_id = "$event0", .sender = alice };
    try loseAnswerAndRetry(&a, &hub, relation(secret_room, .{ .reply = root }, "secret reply"), "/send/m.room.encrypted/");
    try std.testing.expectEqual(2, hub.events.items.len);
    try a.expectOutcome(relation(secret_room, .{ .edit = .{ .event_id = "$event0", .msgtype = "m.text" } }, "secret edit"), .sent);
    try a.expectOutcome(relation(secret_room, .{ .reaction = .{ .event_id = "$event0", .key = "👍" } }, ""), .sent);
    try a.expectOutcome(relation(secret_room, .{ .thread = .{ .root = "$event0", .latest = "$event1" } }, "secret thread"), .sent);
    for (hub.events.items) |event| try std.testing.expectEqualStrings("m.room.encrypted", event.value.object.get("type").?.string);
    // The server aggregates on the cleartext relation.
    try std.testing.expectEqualStrings("m.annotation", hub.events.items[3].value.object.get("content").?.object.get("m.relates_to").?.object.get("rel_type").?.string);
    for ([_]Text{ "secret root", "secret reply", "secret edit", "secret thread" }) |text| try hub.expectNeverReceived(text);
    try std.testing.expectEqual(0, hub.count("/send/m.room.message/"));
    try std.testing.expectEqual(0, hub.count("/send/m.reaction/"));

    try b.sync(2);
    var reader = try b.read(secret_room, .all);
    defer reader.deinit(io);
    const items = reader.messages.items;
    try std.testing.expectEqual(3, items.len);
    try std.testing.expectEqualStrings("secret edit", items[0].body);
    try std.testing.expectEqual(1, items[0].reactions[0].count);
    try std.testing.expectEqual(1, items[0].thread_reply_count);
    try std.testing.expectEqualStrings("secret edit", items[1].reply_to.?.body.?);
}

/// A joined room of `/sync`: a name, and `m.space` with its children when `space_children` is set.
fn joinedRoomState(comptime name: Text, comptime space_children: ?[]const Text) Text {
    comptime {
        const tail = ",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$e\",\"origin_server_ts\":1,\"content\":";
        var events: Text = "{\"type\":\"m.room.name\",\"state_key\":\"\"" ++ tail ++ "{\"name\":\"" ++ name ++ "\"}}";
        if (space_children) |children| {
            events = events ++ ",{\"type\":\"m.room.create\",\"state_key\":\"\"" ++ tail ++ "{\"type\":\"m.space\",\"room_version\":\"11\"}}";
            for (children) |child| events = events ++ ",{\"type\":\"m.space.child\",\"state_key\":\"" ++ child ++ "\"" ++ tail ++ "{\"via\":[\"matrix.test\"]}}";
        }
        return "{\"state_after\":{\"events\":[" ++ events ++ "]}}";
    }
}

test "spaces are not rooms, reach nested rooms through cycles, and only the outermost are top level" {
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *TestServer, target: Text, _: Text, _: Text) TestServer.Reply {
            if (std.mem.find(u8, target, "since=") != null) return .{ .status = "200 OK", .body = "{\"next_batch\":\"s1\"}" };
            if (std.mem.find(u8, target, "/sync") == null) return .{ .status = "404 Not Found", .body = "{}" };
            return .{
                .status = "200 OK",
                .body = comptime ("{\"next_batch\":\"s1\",\"rooms\":{\"join\":{" ++
                    "\"!work:matrix.test\":" ++ joinedRoomState("Work", &.{ "!team:matrix.test", "!general:matrix.test", "!unjoined:matrix.test" }) ++
                    // A cycle back to the outer space.
                    ",\"!team:matrix.test\":" ++ joinedRoomState("Team", &.{ "!work:matrix.test", "!deep:matrix.test" }) ++
                    ",\"!x:matrix.test\":" ++ joinedRoomState("Xray", &.{"!y:matrix.test"}) ++
                    ",\"!y:matrix.test\":" ++ joinedRoomState("Yankee", &.{"!x:matrix.test"}) ++
                    ",\"!general:matrix.test\":" ++ joinedRoomState("General", null) ++
                    ",\"!deep:matrix.test\":" ++ joinedRoomState("Deep", null) ++
                    ",\"!loose:matrix.test\":" ++ joinedRoomState("Loose", null) ++ "}}}"),
            };
        }
    }.handle);
    defer server.deinit();
    var p: Party = undefined;
    try p.start(&server, alice, "D1", false);
    defer p.deinit();
    try p.sync(1);

    const joined = p.worker.rooms.items;
    try std.testing.expectEqual(3, joined.len);
    for (joined, [_]Text{ "Deep", "General", "Loose" }) |room, name| try std.testing.expectEqualStrings(name, room.title);

    const spaces = p.worker.rooms.spaces;
    try std.testing.expectEqual(4, spaces.len);
    for (spaces, [_]Text{ "Team", "Work", "Xray", "Yankee" }) |space, name| try std.testing.expectEqualStrings(name, space.title);
    // Work and Team list each other, so the first one by title stands for both.
    try std.testing.expect(spaces[0].top_level and !spaces[1].top_level);
    try std.testing.expect(spaces[2].top_level and !spaces[3].top_level);
    for (spaces[0..2]) |space| {
        for ([_]Text{ "!general:matrix.test", "!deep:matrix.test" }) |id| try std.testing.expect(space.contains(id));
        try std.testing.expect(!space.contains("!loose:matrix.test"));
    }
}

/// Records directory requests with their full path, and answers them.
const DirectoryServer = struct {
    fn handle(server: *TestServer, request: TestServer.Request) TestServer.Reply {
        const self: *Recorder = @ptrCast(@alignCast(server.userdata.?));
        if (std.mem.endsWith(u8, request.target, "/refresh")) _ = server.refresh_calls.fetchAdd(1, .monotonic);
        if (EmptySync.reply(request.target)) |known| return known;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const a = self.arena.allocator();
        const line = std.fmt.allocPrint(a, "{s} {s} {s}", .{ request.method, request.target["/_matrix/client/".len..], request.body }) catch unreachable;
        self.lines.append(a, line) catch unreachable;
        if (self.next) |once| {
            self.next = null;
            return once;
        }
        if (std.mem.find(u8, line, "/hierarchy") != null) return .{ .status = "200 OK", .body = hierarchy_page };
        if (std.mem.find(u8, line, "publicRooms") != null) return .{ .status = "200 OK", .body = "{\"chunk\":[],\"next_batch\":\"p2\"}" };
        return .{ .status = "200 OK", .body = "{\"room_id\":\"!a:matrix.test\"}" };
    }

    const hierarchy_page =
        \\{"rooms":[
        \\{"room_id":"!s:matrix.test","name":"Work","room_type":"m.space","num_joined_members":3,"world_readable":false,"guest_can_join":false,
        \\ "children_state":[{"type":"m.space.child","state_key":"!a:matrix.test","sender":"@bob:matrix.test","origin_server_ts":1,"content":{"via":["one.test","two.test"]}}]},
        \\{"room_id":"!a:matrix.test","name":"Secret\nplans","canonical_alias":"#a:matrix.test","join_rule":"knock","encryption":"m.megolm.v1.aes-sha2","num_joined_members":7,"world_readable":false,"guest_can_join":false,"children_state":[]}
        \\],"next_batch":"n 2"}
    ;
};

test "space and public directory requests page with the server token, refresh once, and report failures" {
    var recorder: Recorder = .{};
    defer recorder.arena.deinit();
    var server: TestServer = undefined;
    try server.start(io, Recorder.unused);
    server.userdata = &recorder;
    server.request_handler = DirectoryServer.handle;
    defer server.deinit();
    var a: Party = undefined;
    try a.start(&server, alice, "A", false);
    defer a.deinit();
    try a.sync(1);

    {
        var action = try a.act(.{ .space_hierarchy = .{ .room_id = "!s:matrix.test" } });
        defer action.deinit();
        const page = action.outcome.?.directory;
        try std.testing.expectEqualStrings("n 2", page.next_batch.?);
        try std.testing.expectEqual(2, page.rooms.len);
        try std.testing.expect(page.rooms[0].is_space and !page.rooms[0].encrypted);
        const room = page.rooms[1];
        try std.testing.expectEqualStrings("Secret\nplans", room.name.?);
        try std.testing.expectEqualStrings("#a:matrix.test", room.alias.?);
        try std.testing.expect(room.encrypted and !room.is_space and room.join_rule == .knock);
        try std.testing.expectEqual(7, room.members);
        try std.testing.expectEqualStrings("!a:matrix.test", page.links[0].room_id);
        try std.testing.expectEqualStrings("two.test", page.links[0].via[1]);
    }
    try std.testing.expectEqualStrings("GET v1/rooms/%21s%3Amatrix.test/hierarchy?limit=50 ", recorder.lines.getLast());
    try a.expectOutcome(.{ .space_hierarchy = .{ .room_id = "!s:matrix.test", .from = "n 2" } }, .directory);
    try std.testing.expectEqualStrings("GET v1/rooms/%21s%3Amatrix.test/hierarchy?limit=50&from=n%202 ", recorder.lines.getLast());

    {
        var action = try a.act(.{ .public_rooms = .{ .search_term = "zig", .server = "other.test", .since = "p1" } });
        defer action.deinit();
        // An empty page with a token is not the end.
        try std.testing.expectEqual(0, action.outcome.?.directory.rooms.len);
        try std.testing.expectEqualStrings("p2", action.outcome.?.directory.next_batch.?);
    }
    try std.testing.expectEqualStrings("POST v3/publicRooms?server=other.test {\"limit\":50,\"since\":\"p1\",\"filter\":{\"generic_search_term\":\"zig\"}}", recorder.lines.getLast());

    try a.expectOutcome(.{ .knock_room = .{ .room = "!a:matrix.test", .via = &.{"one.test"} } }, .room_id);
    try std.testing.expectEqualStrings("POST v3/knock/%21a%3Amatrix.test?via=one.test {}", recorder.lines.getLast());

    const before = recorder.lines.items.len;
    recorder.next = .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
    try a.expectOutcome(.{ .public_rooms = .{} }, .directory);
    try std.testing.expectEqual(before + 2, recorder.lines.items.len);
    try std.testing.expectEqual(1, server.refresh_calls.load(.acquire));

    recorder.next = .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
    _ = try a.expectFailure(.{ .space_hierarchy = .{ .room_id = "!s:matrix.test" } }, .forbidden);
    _ = try a.expectFailure(.{ .public_rooms = .{ .server = "not a server" } }, .invalid_request);
    a.worker.offline = true;
    _ = try a.expectFailure(.{ .public_rooms = .{} }, .offline);
}

/// Polls as the window does, and never clicks Retry.
fn waitReady(party: *Party) !void {
    for (0..15_000) |_| {
        party.poll();
        if (party.worker.ready) return;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

test "a lost connection comes back without Retry, and a message that failed waits for it" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);

    hub.fault = .{ .match = "/send/m.room.message/", .status = "503 Service Unavailable" };
    try std.testing.expectError(error.WorkerStopped, a.send(plain_room, "failed"));
    try std.testing.expect(a.worker.offline and !a.worker.ready);
    try waitReady(&a);
    // Neither does other work send it.
    try a.expectOutcome(.{ .set_typing = .{ .room_id = plain_room, .typing = true } }, .done);
    try a.sync(1);
    try std.testing.expectEqual(1, hub.count("/send/m.room.message/"));
    try std.testing.expectEqual(.server, a.worker.outbox_failure.?.kind);
    {
        var reader = try a.read(plain_room, .all);
        defer reader.deinit(io);
        try std.testing.expectEqual(.pending, reader.messages.items[0].delivery);
    }

    // Retry does not wait for the long poll that runs since.
    hub.hold_target = "/sync";
    hub.hold_request.store(true, .release);
    defer hub.hold_request.store(false, .release);
    const syncs = hub.count("/sync");
    for (0..4000) |_| {
        a.poll();
        if (hub.count("/sync") > syncs) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    a.worker.retry();
    for (0..4000) |_| {
        a.poll();
        if (hub.count("/send/m.room.message/") == 2) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    try std.testing.expectEqual(1, hub.events.items.len);
}

test "a message queued offline goes out once the connection is back, and an account opened offline too" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    a.restart();
    a.worker.startOffline();
    _ = a.worker.enqueueText(plain_room, "queued").?;
    try waitReady(&a);
    try std.testing.expect(a.worker.verified and !a.worker.isConnectionLost());
    try std.testing.expectEqual(1, hub.count("/whoami"));
    try std.testing.expectEqual(1, hub.count("/send/m.room.message/"));
}

test "reconnecting waits as long as the server asks, and Retry does not" {
    for ([_]Text{ "/whoami", "/sync", "/refresh" }) |match| {
        var hub: TestHomeserver = undefined;
        try hub.start(&rooms);
        defer hub.deinit();
        var a: Party = undefined;
        try startAll(&hub, &.{.{ &a, alice, "A" }});
        defer a.deinit();
        a.worker.verified = !std.mem.eql(u8, match, "/whoami");
        a.worker.refresh_needed = std.mem.eql(u8, match, "/refresh");
        hub.fault = .{ .match = match, .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"slow\",\"retry_after_ms\":90000}" };
        while (!a.worker.offline) {
            a.poll();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        const before = hub.log.items.len;
        // Longer than the first delay without the server's.
        for (0..1500) |_| {
            a.poll();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(a.worker.offline);
        try std.testing.expectEqual(before, hub.log.items.len);
        a.worker.retry();
        a.poll();
        try std.testing.expect(a.worker.isBusy());
        try waitReady(&a);
    }
}

test "an ended session and a closed storage never reconnect" {
    var hub: TestHomeserver = undefined;
    try hub.start(&rooms);
    defer hub.deinit();
    var parties: [2]Party = undefined;
    try startAll(&hub, &.{ .{ &parties[0], alice, "A" }, .{ &parties[1], bob, "B" } });
    defer for (&parties) |*party| party.deinit();
    for (&parties) |*party| {
        try party.sync(1);
    }
    parties[0].worker.invalid_reason = session_mod.invalid_session_message;
    parties[1].worker.storage_failed = true;
    for (&parties) |*party| {
        // Lets the job that runs end.
        for (0..4000) |_| {
            if (party.worker.active_job == .none) break;
            party.poll();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        party.worker.offline = true;
    }
    for (0..1500) |_| {
        for (&parties) |*party| party.poll();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    for (&parties) |*party| try std.testing.expect(party.worker.offline and party.worker.active_job == .none);
}
