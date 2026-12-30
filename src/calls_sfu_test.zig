//! The media of call rooms, with real helpers. Sound and pictures come from the device `zatrix-test`.
const std = @import("std");
const builtin = @import("builtin");
const LiveKit = @import("calls/LiveKit.zig");
const MediaEngine = @import("calls/MediaEngine.zig");
const NativeEngine = @import("calls/NativeEngine.zig");
const PeerAdapter = @import("calls/PeerAdapter.zig");
const Sdp = @import("calls/Sdp.zig");
const rtc_peer_exe = @import("build_options").rtc_peer_exe;
const io = std.testing.io;
const testing = std.testing;
const Text = []const u8;
const Kind = MediaEngine.TrackKind;

/// Somebody else in the room, as one member sees them.
const Seen = struct {
    is_here: bool = false,
    tracks: std.EnumArray(Kind, ?MediaEngine.TrackId) = .initFill(null),
    pictures: std.EnumArray(Kind, usize) = .initFill(0),
    /// Of their voice.
    level: u8 = 0,
};

/// One in the room, with a helper of their own.
const Member = struct {
    name: Text,
    native: NativeEngine = undefined,
    path: [:0]u8 = undefined,
    is_connected: bool = false,
    has_failed: bool = false,
    own: std.EnumArray(Kind, ?MediaEngine.TrackId) = .initFill(null),
    others: std.StringArrayHashMapUnmanaged(Seen) = .empty,

    fn start(self: *Member) !void {
        self.path = try std.Io.Dir.cwd().realPathFileAlloc(io, rtc_peer_exe, testing.allocator);
        self.native = .{ .io = io, .path = self.path };
        errdefer self.deinit();
        for (std.enums.values(MediaEngine.DeviceKind)) |kind| try self.engine().submit(.{ .select_device = .{ .kind = kind, .id = PeerAdapter.test_device } });
    }

    fn deinit(self: *Member) void {
        self.native.deinit();
        for (self.others.keys()) |key| testing.allocator.free(key);
        self.others.deinit(testing.allocator);
        testing.allocator.free(self.path);
    }

    fn engine(self: *Member) MediaEngine {
        return self.native.engine();
    }

    fn connect(self: *Member, session: u64, url: Text, token: Text) !void {
        self.is_connected = false;
        try self.engine().submit(.{ .connect_sfu = .{ .session = session, .url = url, .token = token } });
    }

    fn want(self: *Member, other: Text, kind: Kind, wanted: bool) !void {
        try self.engine().submit(.{ .set_subscription = .{ .session = 1, .participant = other, .kind = kind, .subscribed = wanted } });
    }

    fn see(self: *Member, other: Text) !*Seen {
        const entry = try self.others.getOrPut(testing.allocator, other);
        if (!entry.found_existing) {
            entry.key_ptr.* = try testing.allocator.dupe(u8, other);
            entry.value_ptr.* = .{};
        }
        return entry.value_ptr;
    }

    fn step(self: *Member) !void {
        var events: [1]MediaEngine.Event = undefined;
        while (self.engine().drain(&events) == 1) switch (events[0]) {
            .connection => |change| {
                try testing.expect(change.state != .failed);
                self.is_connected = change.state == .connected;
            },
            .participant_joined => |joined| (try self.see(joined.participant)).is_here = true,
            .participant_left => |left| (try self.see(left.participant)).* = .{},
            .track_added => |track| if (track.is_local) self.own.set(track.kind, track.track) else {
                const other = try self.see(track.participant);
                try testing.expect(other.is_here);
                other.tracks.set(track.kind, track.track);
            },
            .track_removed => |gone| {
                for (std.enums.values(Kind)) |kind| {
                    if (self.own.get(kind) == gone.track) self.own.set(kind, null);
                    for (self.others.values()) |*other| if (other.tracks.get(kind) == gone.track) other.tracks.set(kind, null);
                }
            },
            .frame_ready => |ready| {
                var lease = self.engine().acquire(ready.track) orelse continue;
                defer lease.release();
                for (self.others.values()) |*other| for (std.enums.values(Kind)) |kind| if (other.tracks.get(kind) == ready.track) {
                    // A picture, and not only black.
                    if (!@import("calls_transport_test.zig").hasColor(lease.bgra)) return error.NoPicture;
                    other.pictures.getPtr(kind).* += 1;
                };
            },
            .active_speakers => |active| {
                for (self.others.values()) |*other| other.level = 0;
                for (active.speakers) |speaker| (try self.see(speaker.participant)).level = speaker.level;
            },
            .failed => self.has_failed = true,
            .permission_denied => return error.PermissionDenied,
            else => {},
        };
    }
};

fn until(members: []const *Member, context: anytype, comptime done: fn (@TypeOf(context)) anyerror!bool) !void {
    for (0..3000) |_| {
        for (members) |member| try member.step();
        if (try done(context)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    for (members) |member| {
        std.debug.print("{s}: connected {}, failed {}\n", .{ member.name, member.is_connected, member.has_failed });
        for (member.others.keys(), member.others.values()) |name, other| std.debug.print("  {s}: {}\n", .{ name, other });
    }
    return error.Timeout;
}

/// Lets `name` into the room, as `lk-jwt-service` does.
fn tokenAlloc(name: Text) ![]u8 {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const claims = try std.fmt.allocPrint(testing.allocator, "{{\"iss\":\"devkey\",\"sub\":\"{s}\",\"nbf\":{d},\"exp\":{d},\"video\":{{\"room\":\"zatrix\",\"roomJoin\":true,\"canPublish\":true,\"canSubscribe\":true}}}}", .{ name, now - 60, now + 600 });
    defer testing.allocator.free(claims);
    const encoder = std.base64.url_safe_no_pad.Encoder;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encoder.encodeWriter(&out.writer, "{\"alg\":\"HS256\",\"typ\":\"JWT\"}");
    try out.writer.writeByte('.');
    try encoder.encodeWriter(&out.writer, claims);
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, out.written(), "secret");
    try out.writer.writeByte('.');
    try encoder.encodeWriter(&out.writer, &mac);
    return out.toOwnedSlice();
}

test "three helpers meet on a real LiveKit server" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Of `livekit-server --dev`, see docs/testing.md.
    const url = testing.environ.getPosix("ZATRIX_TEST_LIVEKIT") orelse return error.SkipZigTest;
    var anna: Member = .{ .name = "anna" };
    var ben: Member = .{ .name = "ben" };
    var cleo: Member = .{ .name = "cleo" };
    const all = [_]*Member{ &anna, &ben, &cleo };
    var started: usize = 0;
    defer for (all[0..started]) |member| member.deinit();
    for (all) |member| {
        try member.start();
        started += 1;
        const token = try tokenAlloc(member.name);
        defer testing.allocator.free(token);
        try member.connect(1, url, token);
    }
    try until(&all, all, struct {
        fn done(members: [3]*Member) !bool {
            for (members) |member| {
                if (!member.is_connected) return false;
                for (members) |other| if (other != member and !(try member.see(other.name)).is_here) return false;
            }
            return true;
        }
    }.done);

    // All of them speak, and two have a camera.
    for (all) |member| try member.engine().submit(.{ .set_enabled = .{ .session = 1, .kind = .microphone, .enabled = true } });
    for (all[0..2]) |member| try member.engine().submit(.{ .set_enabled = .{ .session = 1, .kind = .camera, .enabled = true } });
    try until(&all, all, struct {
        fn done(members: [3]*Member) !bool {
            for (members) |member| for (members, 0..) |other, index| if (other != member) {
                const seen = try member.see(other.name);
                if (seen.tracks.get(.microphone) == null) return false;
                if ((seen.tracks.get(.camera) != null) != (index < 2)) return false;
            };
            return true;
        }
    }.done);
    // Nobody asked for a picture yet.
    for (all) |member| for (member.others.values()) |other| try testing.expectEqual(0, other.pictures.get(.camera));

    for (all) |member| for (all) |other| if (other != member) {
        try member.want(other.name, .microphone, true);
        try member.want(other.name, .camera, true);
    };
    try until(&all, all, struct {
        fn done(members: [3]*Member) !bool {
            for (members) |member| for (members, 0..) |other, index| if (other != member) {
                const seen = try member.see(other.name);
                // The server names only those who are listened to.
                if (seen.level == 0 or index < 2 and seen.pictures.get(.camera) < 5) return false;
            };
            return true;
        }
    }.done);

    // Out of sight, in sight again, and a second time.
    for (0..3) |_| {
        try cleo.want("anna", .camera, false);
        for (0..100) |_| {
            for (all) |member| try member.step();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        const seen = try cleo.see("anna");
        const before = seen.pictures.get(.camera);
        for (0..100) |_| {
            for (all) |member| try member.step();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try testing.expectEqual(before, seen.pictures.get(.camera));
        try cleo.want("anna", .camera, true);
        try until(&all, .{ seen, before }, struct {
            fn done(context: struct { *Seen, usize }) !bool {
                return context[0].pictures.get(.camera) > context[1] + 5;
            }
        }.done);
    }

    // A shared screen beside the camera, twice.
    for (0..2) |_| {
        try ben.engine().submit(.{ .start_share = .{ .session = 1, .source = PeerAdapter.test_device } });
        try until(&all, &anna, struct {
            fn done(member: *Member) !bool {
                return (try member.see("ben")).tracks.get(.screen) != null;
            }
        }.done);
        const seen = try anna.see("ben");
        const before = seen.pictures.get(.screen);
        try anna.want("ben", .screen, true);
        try until(&all, .{ seen, before }, struct {
            fn done(context: struct { *Seen, usize }) !bool {
                return context[0].pictures.get(.screen) > context[1] + 5;
            }
        }.done);
        try ben.engine().submit(.{ .stop_share = .{ .session = 1 } });
        try until(&all, &anna, struct {
            fn done(member: *Member) !bool {
                return (try member.see("ben")).tracks.get(.screen) == null;
            }
        }.done);
    }

    // Muting is silence for the others.
    try ben.engine().submit(.{ .set_enabled = .{ .session = 1, .kind = .microphone, .enabled = false } });
    try until(&all, &anna, struct {
        fn done(member: *Member) !bool {
            const seen = try member.see("ben");
            return seen.tracks.get(.microphone) == null and seen.level == 0;
        }
    }.done);
    try ben.engine().submit(.{ .set_enabled = .{ .session = 1, .kind = .microphone, .enabled = true } });
    try until(&all, &anna, struct {
        fn done(member: *Member) !bool {
            const seen = try member.see("ben");
            return seen.tracks.get(.microphone) != null and seen.level > 0;
        }
    }.done);

    // Whoever leaves is gone at once for the others.
    try cleo.engine().submit(.{ .disconnect_sfu = .{ .session = 1 } });
    try until(&all, &anna, struct {
        fn done(member: *Member) !bool {
            return !(try member.see("cleo")).is_here;
        }
    }.done);
    // Under the same name, and with one that the server refuses.
    const token = try tokenAlloc("cleo");
    defer testing.allocator.free(token);
    try cleo.connect(2, url, token);
    try until(&all, &cleo, struct {
        fn done(member: *Member) !bool {
            return member.is_connected and (try member.see("anna")).tracks.get(.camera) != null;
        }
    }.done);
    try testing.expect(!cleo.has_failed);
    try cleo.connect(3, url, "synthetic");
    try until(&all, &cleo, struct {
        fn done(member: *Member) !bool {
            return member.has_failed;
        }
    }.done);
}

/// A server that knows one client. For its media it has two helpers in direct calls: `listener` gets what the
/// client sends, and `speaker` is Ben, who sends sound and pictures.
const FakeServer = struct {
    const Subscription = struct { sid: [6]u8, wanted: bool };

    listening: std.Io.net.Server,
    task: std.Io.Future(void) = undefined,
    mutex: std.Io.Mutex = .init,
    /// Set once the client is there.
    socket: ?*std.http.Server.WebSocket = null,
    requests: std.ArrayList([]u8) = .empty,
    /// A client that cannot get in.
    is_refusing: bool = false,
    is_gone: bool = false,
    was_asked: bool = false,
    listener: Member = .{ .name = "listener" },
    speaker: Member = .{ .name = "speaker" },
    offer: ?[]u8 = null,
    /// What the client said, in this order.
    tracks: usize = 0,
    offers: usize = 0,
    mutes: std.ArrayList(bool) = .empty,
    subscriptions: std.ArrayList(Subscription) = .empty,
    has_left: bool = false,
    /// Of the listener.
    heard: bool = false,
    pictures: usize = 0,
    is_unavailable: bool = false,

    fn start(self: *FakeServer) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .listening = try address.listen(io, .{}) };
        self.task = try io.concurrent(serve, .{self});
    }

    fn deinit(self: *FakeServer) void {
        self.task.cancel(io);
        self.listening.deinit(io);
        for (self.requests.items) |bytes| testing.allocator.free(bytes);
        self.requests.deinit(testing.allocator);
        self.mutes.deinit(testing.allocator);
        self.subscriptions.deinit(testing.allocator);
        if (self.offer) |sdp| testing.allocator.free(sdp);
    }

    fn urlAlloc(self: *FakeServer) ![]u8 {
        return std.fmt.allocPrint(testing.allocator, "ws://127.0.0.1:{d}", .{self.listening.socket.address.getPort()});
    }

    fn serve(self: *FakeServer) void {
        self.accept() catch {};
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.socket = null;
        self.is_gone = true;
    }

    fn accept(self: *FakeServer) !void {
        const stream = try self.listening.accept(io);
        defer stream.close(io);
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            self.was_asked = true;
        }
        var buffers: [2][64 * 1024]u8 = undefined;
        var reader = stream.reader(io, &buffers[0]);
        var writer = stream.writer(io, &buffers[1]);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        if (self.is_refusing) return request.respond("no", .{ .status = .unauthorized });
        // The token is not in the address, which servers write to their logs.
        if (!std.mem.startsWith(u8, request.head.target, "/rtc?") or std.mem.find(u8, request.head.target, "synthetic") != null) return error.WrongTarget;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization") and std.mem.eql(u8, header.value, "Bearer synthetic")) break;
        } else return error.NoToken;
        var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
        try socket.flush();
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            self.socket = &socket;
        }
        while (true) {
            const message = try socket.readSmallMessage();
            if (message.opcode != .binary) continue;
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            try self.requests.append(testing.allocator, try testing.allocator.dupe(u8, message.data));
        }
    }

    /// A `SignalResponse` with one field.
    fn answer(self: *FakeServer, number: u32, payload: Text) !void {
        var message: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer message.deinit();
        try message.bytes(number, payload);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.socket) |socket| try socket.writeMessage(message.out.items, .binary);
    }

    fn describe(self: *FakeServer, number: u32, kind: Text, sdp: Text) !void {
        var payload: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer payload.deinit();
        try payload.bytes(1, kind);
        try payload.bytes(2, sdp);
        try self.answer(number, payload.out.items);
    }

    fn welcome(self: *FakeServer) !void {
        var join: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer join.deinit();
        try join.bytes(2, "\x0a\x07PA_anna\x12\x04anna");
        var ben: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer ben.deinit();
        try self.describeBen(&ben, false);
        try join.bytes(3, ben.out.items);
        try self.answer(1, join.out.items);
    }

    /// Tells of one participant, with one camera or none.
    fn tell(self: *FakeServer, sid: Text, name: Text, camera: Text) !void {
        return self.tellTrack(sid, name, camera, .camera, false);
    }

    fn tellTrack(self: *FakeServer, sid: Text, name: Text, id: Text, source: LiveKit.Source, is_muted: bool) !void {
        var track: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer track.deinit();
        try track.bytes(1, id);
        try track.int(4, @intFromBool(is_muted));
        try track.int(9, @backingInt(source));
        var participant: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer participant.deinit();
        try participant.bytes(1, sid);
        try participant.bytes(2, name);
        try participant.int(3, 2);
        if (id.len > 0) try participant.bytes(4, track.out.items);
        var update: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer update.deinit();
        try update.bytes(1, participant.out.items);
        try self.answer(5, update.out.items);
    }

    fn describeBen(self: *FakeServer, out: *LiveKit.Writer, is_muted: bool) !void {
        try out.bytes(1, "PA_ben");
        try out.bytes(2, "ben");
        try out.int(3, 2);
        const parsed = Sdp.parse(self.offer.?);
        for (parsed.sections()) |section| {
            var track: LiveKit.Writer = .{ .gpa = testing.allocator };
            defer track.deinit();
            try track.bytes(1, section.track);
            try track.int(4, @intFromBool(is_muted));
            try track.int(9, @backingInt(@as(LiveKit.Source, if (section.kind == .audio) .microphone else .camera)));
            try out.bytes(4, track.out.items);
        }
    }

    fn trickle(self: *FakeServer, target: u64, candidate: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(testing.allocator, .{ .candidate = candidate.candidate, .sdpMid = candidate.sdp_mid, .sdpMLineIndex = candidate.sdp_m_line_index }, .{});
        defer testing.allocator.free(json);
        var payload: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer payload.deinit();
        try payload.bytes(1, json);
        try payload.int(2, target);
        try self.answer(4, payload.out.items);
    }

    fn step(self: *FakeServer) !void {
        var events: [1]MediaEngine.Event = undefined;
        while (self.speaker.engine().drain(&events) == 1) switch (events[0]) {
            .local_description => |local| self.offer = try testing.allocator.dupe(u8, local.sdp),
            .local_candidate => |candidate| {
                // Those before the client is there are part of nothing, but there are always some after.
                try self.trickle(1, candidate);
            },
            .failed => self.is_unavailable = true,
            else => {},
        };
        while (self.listener.engine().drain(&events) == 1) switch (events[0]) {
            .local_description => |local| try self.describe(2, "answer", local.sdp),
            .local_candidate => |candidate| try self.trickle(0, candidate),
            .track_added => |track| self.heard = self.heard or track.kind == .microphone and !track.is_local,
            .frame_ready => |ready| {
                var lease = self.listener.engine().acquire(ready.track) orelse continue;
                defer lease.release();
                self.pictures += 1;
            },
            .failed => self.is_unavailable = true,
            else => {},
        };
        try self.readAll();
    }

    fn readAll(self: *FakeServer) !void {
        while (true) {
            const bytes = bytes: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.requests.items.len == 0) return;
                break :bytes self.requests.orderedRemove(0);
            };
            defer testing.allocator.free(bytes);
            try self.read(bytes);
        }
    }

    fn read(self: *FakeServer, bytes: Text) !void {
        var reader = LiveKit.read(bytes);
        const field = (try reader.next()).?;
        var one: Text = "";
        var two: LiveKit.Field = .{ .number = 2, .value = .{ .number = 0 } };
        var source: u64 = 0;
        var inner = LiveKit.read(field.text());
        while (try inner.next()) |part| switch (part.number) {
            1 => one = part.text(),
            2 => two = part,
            8 => source = part.int(),
            else => {},
        };
        switch (field.number) {
            1 => {
                // The server knows each track before it comes.
                var named: usize = 0;
                const parsed = Sdp.parse(two.text());
                for (parsed.sections()) |section| named += @intFromBool(section.track.len > 0);
                try testing.expectEqual(self.tracks, named);
                self.offers += 1;
                const engine = self.listener.engine();
                try engine.submit(.{ .remote_description = .{ .session = 1, .kind = .offer, .sdp = two.text() } });
                try engine.submit(.{ .create_answer = .{ .session = 1 } });
            },
            2 => try self.speaker.engine().submit(.{ .remote_description = .{ .session = 1, .kind = .answer, .sdp = two.text() } }),
            3 => {
                const parsed = try std.json.parseFromSlice(struct { candidate: Text, sdpMid: Text, sdpMLineIndex: u32 }, testing.allocator, one, .{});
                defer parsed.deinit();
                const engine = (if (two.has()) &self.speaker else &self.listener).engine();
                try engine.submit(.{ .remote_candidate = .{ .session = 1, .candidate = parsed.value.candidate, .sdp_mid = parsed.value.sdpMid, .sdp_m_line_index = parsed.value.sdpMLineIndex } });
            },
            4 => {
                self.tracks += 1;
                var payload: LiveKit.Writer = .{ .gpa = testing.allocator };
                defer payload.deinit();
                try payload.bytes(1, one);
                try payload.bytes(2, if (source == 2) "\x0a\x06TR_mic" else "\x0a\x06TR_cam");
                try self.answer(6, payload.out.items);
            },
            5 => if (std.mem.eql(u8, one, "TR_mic")) try self.mutes.append(testing.allocator, two.has()),
            6 => try self.subscriptions.append(testing.allocator, .{ .sid = one[0..6].*, .wanted = two.has() }),
            8 => self.has_left = true,
            else => {},
        }
    }

    /// Until the client changed this many subscriptions. Needs no helper but that of the client.
    fn awaitWants(self: *FakeServer, client: *Member, count: usize) !void {
        for (0..3000) |_| {
            try client.step();
            try self.readAll();
            if (self.subscriptions.items.len >= count) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }

    /// Until `done`, for the client and both helpers. Without what WebRTC needs there is nothing to test.
    fn until(self: *FakeServer, client: *Member, context: anytype, comptime done: fn (@TypeOf(context), *FakeServer, *Member) bool) !void {
        for (0..3000) |_| {
            try client.step();
            try self.step();
            if (self.is_unavailable) return error.SkipZigTest;
            if (done(context, self, client)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("connected {}, failed {}, {d} tracks, {d} offers, {d} subscriptions, heard {}, {d} pictures\n", .{ client.is_connected, client.has_failed, self.tracks, self.offers, self.subscriptions.items.len, self.heard, self.pictures });
        for (client.others.keys(), client.others.values()) |name, other| std.debug.print("  {s}: {}\n", .{ name, other });
        return error.Timeout;
    }
};

test "a helper sends to a server and receives from it only what it asked for" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server: FakeServer = undefined;
    try server.start();
    defer server.deinit();
    for ([_]*Member{ &server.listener, &server.speaker }) |member| try member.start();
    defer for ([_]*Member{ &server.listener, &server.speaker }) |member| member.deinit();
    try server.listener.engine().submit(.{ .open_peer = .{ .session = 1, .microphone = false } });
    try server.speaker.engine().submit(.{ .open_peer = .{ .session = 1, .camera = true } });
    try server.speaker.engine().submit(.{ .create_offer = .{ .session = 1 } });
    var anna: Member = .{ .name = "anna" };
    try anna.start();
    defer anna.deinit();
    const engine = anna.engine();
    const url = try server.urlAlloc();
    defer testing.allocator.free(url);
    try server.until(&anna, {}, struct {
        fn done(_: void, self: *FakeServer, _: *Member) bool {
            return self.offer != null;
        }
    }.done);
    try anna.connect(1, url, "synthetic");
    try server.until(&anna, {}, struct {
        fn done(_: void, self: *FakeServer, _: *Member) bool {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return self.socket != null;
        }
    }.done);
    try server.welcome();
    try server.describe(3, "offer", server.offer.?);
    // Those that were found before.
    try server.until(&anna, {}, struct {
        fn done(_: void, _: *FakeServer, client: *Member) bool {
            const ben = client.others.getPtr("ben") orelse return false;
            return client.is_connected and ben.tracks.get(.camera) != null and ben.tracks.get(.microphone) != null;
        }
    }.done);
    // This server sends pictures that nobody wanted, and they lead nowhere.
    for (0..100) |_| {
        try anna.step();
        try server.step();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    const ben = anna.others.getPtr("ben").?;
    try testing.expectEqual(0, ben.pictures.get(.camera));
    try testing.expectEqual(0, server.subscriptions.items.len + server.tracks);
    try anna.want("ben", .camera, true);
    try anna.want("nobody", .camera, true);
    try server.until(&anna, ben, struct {
        fn done(seen: *Seen, _: *FakeServer, _: *Member) bool {
            return seen.pictures.get(.camera) > 5;
        }
    }.done);
    try testing.expectEqual(1, server.subscriptions.items.len);

    // Muted is gone, and the app has to ask again.
    for ([_]bool{ true, false }) |is_muted| {
        var update: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer update.deinit();
        var participant: LiveKit.Writer = .{ .gpa = testing.allocator };
        defer participant.deinit();
        try server.describeBen(&participant, is_muted);
        try update.bytes(1, participant.out.items);
        try server.answer(5, update.out.items);
        try server.until(&anna, .{ ben, is_muted }, struct {
            fn done(context: struct { *Seen, bool }, _: *FakeServer, _: *Member) bool {
                return (context[0].tracks.get(.camera) == null) == context[1];
            }
        }.done);
    }
    const before = ben.pictures.get(.camera);
    for (0..50) |_| {
        try anna.step();
        try server.step();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(before, ben.pictures.get(.camera));

    // The other way.
    try engine.submit(.{ .set_enabled = .{ .session = 1, .kind = .microphone, .enabled = true } });
    try engine.submit(.{ .set_enabled = .{ .session = 1, .kind = .camera, .enabled = true } });
    try server.until(&anna, {}, struct {
        fn done(_: void, self: *FakeServer, _: *Member) bool {
            return self.heard and self.pictures > 5;
        }
    }.done);
    try testing.expectEqual(2, server.tracks);
    try engine.submit(.{ .set_enabled = .{ .session = 1, .kind = .microphone, .enabled = false } });
    try engine.submit(.{ .set_enabled = .{ .session = 1, .kind = .microphone, .enabled = true } });
    try server.until(&anna, {}, struct {
        fn done(_: void, self: *FakeServer, _: *Member) bool {
            return self.mutes.items.len >= 2;
        }
    }.done);
    try testing.expectEqualSlices(bool, &.{ true, false }, server.mutes.items[server.mutes.items.len - 2 ..]);

    try engine.submit(.{ .disconnect_sfu = .{ .session = 1 } });
    try server.until(&anna, {}, struct {
        fn done(_: void, self: *FakeServer, _: *Member) bool {
            return self.has_left;
        }
    }.done);
    try testing.expect(!anna.has_failed);
}

test "a track that replaces another is asked for instead of it, and late news of a former connection change nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server: FakeServer = undefined;
    try server.start();
    defer server.deinit();
    var anna: Member = .{ .name = "anna" };
    try anna.start();
    defer anna.deinit();
    const url = try server.urlAlloc();
    defer testing.allocator.free(url);
    try anna.connect(1, url, "synthetic");
    for (0..3000) |_| {
        server.mutex.lockUncancelable(io);
        const is_there = server.socket != null;
        server.mutex.unlock(io);
        if (is_there) break;
        try anna.step();
        // Without what WebRTC needs, nobody comes.
        if (anna.has_failed) return error.SkipZigTest;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try server.answer(1, "\x12\x0f\x0a\x07PA_anna\x12\x04anna");
    try server.tell("PA_ben", "ben", "TR_one");
    // Names that the app could not read must not end the helper or the call.
    try server.tell("PA_bad", "\xff\xfe", "TR_bad");
    try server.tell("PA_big", &@as([5000]u8, @splat('a')), "TR_big");
    try until(&.{&anna}, &anna, struct {
        fn done(member: *Member) !bool {
            return (try member.see("ben")).tracks.get(.camera) != null;
        }
    }.done);
    try anna.want("ben", .camera, true);
    try server.awaitWants(&anna, 1);
    try server.tell("PA_ben", "ben", "TR_two");
    try server.awaitWants(&anna, 3);
    // Ben comes back before the server noticed that he was gone.
    try server.tell("PA_new", "ben", "TR_new");
    try server.awaitWants(&anna, 5);
    try server.tell("PA_ben", "ben", "");
    try server.tell("PA_eve", "eve", "TR_eve");
    try until(&.{&anna}, &anna, struct {
        fn done(member: *Member) !bool {
            return (try member.see("eve")).tracks.get(.camera) != null;
        }
    }.done);
    try testing.expect((try anna.see("ben")).tracks.get(.camera) != null);
    // A voice that is back comes at once, but not for long if the app does not ask for it again.
    try server.tellTrack("PA_eve", "eve", "TR_mic", .microphone, false);
    try until(&.{&anna}, &anna, struct {
        fn done(member: *Member) !bool {
            return (try member.see("eve")).tracks.get(.microphone) != null;
        }
    }.done);
    try anna.want("eve", .microphone, true);
    try server.awaitWants(&anna, 6);
    for ([_]bool{ true, false }) |is_muted| try server.tellTrack("PA_eve", "eve", "TR_mic", .microphone, is_muted);
    try server.awaitWants(&anna, 7);
    try testing.expect(!anna.has_failed);
    for ([_]FakeServer.Subscription{
        .{ .sid = "TR_one".*, .wanted = true },
        .{ .sid = "TR_one".*, .wanted = false },
        .{ .sid = "TR_two".*, .wanted = true },
        .{ .sid = "TR_two".*, .wanted = false },
        .{ .sid = "TR_new".*, .wanted = true },
        .{ .sid = "TR_mic".*, .wanted = true },
        .{ .sid = "TR_mic".*, .wanted = false },
    }, server.subscriptions.items) |expected, found| try testing.expectEqualDeep(expected, found);
}

test "a server that refuses, says nonsense or goes away ends the call, and one that is silent does not block it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for (std.enums.values(enum { refuses, lies, goes, is_silent })) |way| {
        var server: FakeServer = undefined;
        try server.start();
        defer server.deinit();
        server.is_refusing = way == .refuses;
        var anna: Member = .{ .name = "anna" };
        try anna.start();
        defer anna.deinit();
        const url = try server.urlAlloc();
        defer testing.allocator.free(url);
        try anna.connect(1, url, "synthetic");
        for (0..3000) |_| {
            server.mutex.lockUncancelable(io);
            const is_there = server.socket != null or server.is_gone;
            const was_asked = server.was_asked;
            server.mutex.unlock(io);
            if (is_there) break;
            try anna.step();
            // Without what WebRTC needs, nobody comes.
            if (anna.has_failed and !was_asked) return error.SkipZigTest;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.Timeout;
        switch (way) {
            .refuses => {},
            .lies => try server.answer(1, "\x12\x7f"),
            .goes => server.task.cancel(io),
            .is_silent => {
                // Before the server said a word.
                try anna.engine().submit(.{ .disconnect_sfu = .{ .session = 1 } });
                try anna.engine().submit(.{ .preview = .{ .enabled = true } });
                try until(&.{&anna}, &anna, struct {
                    fn done(member: *Member) !bool {
                        return member.own.get(.camera) != null or member.has_failed;
                    }
                }.done);
                continue;
            },
        }
        try until(&.{&anna}, &anna, struct {
            fn done(member: *Member) !bool {
                return member.has_failed;
            }
        }.done);
        try testing.expect(!anna.is_connected);
    }
}
