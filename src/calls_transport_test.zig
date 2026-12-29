//! The frame mailbox, the messages to the media helper, and both media engines.
const std = @import("std");
const builtin = @import("builtin");
const MediaEngine = @import("calls/MediaEngine.zig");
const FrameMailbox = @import("calls/FrameMailbox.zig");
const Protocol = @import("calls/Protocol.zig");
const FakeEngine = @import("calls/FakeEngine.zig");
const NativeEngine = @import("calls/NativeEngine.zig");
const Devices = @import("calls/Devices.zig");
const RtcHelperHost = @import("calls/RtcHelperHost.zig");
const Sound = @import("Sound.zig");
const c = @import("rtc_adapter");
const rtc_peer_exe = @import("build_options").rtc_peer_exe;
const io = std.testing.io;
const testing = std.testing;
const Text = []const u8;

const small = 16 * 16 * 4;

fn mailbox() !FrameMailbox {
    const memory = try testing.allocator.alignedAlloc(u8, .fromByteUnits(FrameMailbox.alignment), FrameMailbox.sizeFor(small));
    @memset(memory, 0);
    return .init(memory, small);
}

fn put(box: *FrameMailbox, shade: u8) !void {
    const room = box.reserve(16, 16, 64) orelse return error.Dropped;
    @memset(room.pixels, shade);
    _ = box.commit(room);
}

test "a late reader gets only the newest picture, and memory stays bounded" {
    var box = try mailbox();
    defer testing.allocator.free(box.memory);
    try testing.expectEqual(null, box.acquire());
    for (1..100) |shade| try put(&box, @intCast(shade));
    var lease = box.acquire().?;
    try testing.expectEqual(99, lease.generation);
    try testing.expect(std.mem.allEqual(u8, lease.bgra, 99));
    // The same picture does not come twice.
    try testing.expectEqual(null, box.acquire());

    // What is drawn stays as it is, however many follow.
    for (100..200) |shade| try put(&box, @intCast(shade));
    try testing.expect(std.mem.allEqual(u8, lease.bgra, 99));
    var next = box.acquire().?;
    try testing.expectEqual(199, next.generation);
    try put(&box, 200);
    var last = box.acquire().?;
    // All three slots are taken, so the writer drops its picture and does not wait.
    try testing.expectError(error.Dropped, put(&box, 201));
    lease.release();
    try put(&box, 202);
    next.release();
    last.release();
    box.wipe();
    try testing.expect(std.mem.allEqual(u8, box.memory, 0));
}

test "a picture with impossible dimensions never reaches the screen" {
    try testing.expectEqual(small, FrameMailbox.sizeOf(16, 16, 64, small).?);
    // Padding at the end of rows is fine.
    try testing.expectEqual(1024, FrameMailbox.sizeOf(8, 16, 64, small).?);
    for ([_][3]u32{
        .{ 0, 16, 64 },      .{ 16, 0, 64 },  .{ 16, 16, 60 },          .{ 16, 16, 66 },                         .{ 16, 17, 64 },
        .{ 4097, 1, 16388 }, .{ 1, 4097, 4 }, .{ 1, 4096, 0xfffffffc }, .{ 0xffffffff, 0xffffffff, 0xfffffffc }, .{ 0x40000001, 1, 4 },
    }) |bad| try testing.expectEqual(null, FrameMailbox.sizeOf(bad[0], bad[1], bad[2], small));

    // The other process can write anything into its slots.
    var box = try mailbox();
    defer testing.allocator.free(box.memory);
    try put(&box, 1);
    const slots: *[FrameMailbox.slot_count]FrameMailbox.Slot = @ptrCast(box.memory.ptr);
    slots[0].height = 5000;
    try testing.expectEqual(null, box.acquire());
    slots[1].state.store(77, .release);
    try put(&box, 2);
    var lease = box.acquire().?;
    defer lease.release();
    try testing.expectEqual(2, lease.bgra[0]);
}

fn roundTrip(message: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = try Protocol.encode(testing.allocator, message);
    defer testing.allocator.free(bytes);
    const header = try Protocol.header(bytes[0..Protocol.header_len]);
    const payload = bytes[Protocol.header_len..];
    try testing.expectEqual(payload.len, header.len);
    try testing.expectEqualDeep(message, try Protocol.decode(@TypeOf(message), arena.allocator(), header.tag, payload));
    // Neither a part of it nor more than it is a message.
    for (0..payload.len) |len| try testing.expectError(error.InvalidMessage, Protocol.decode(@TypeOf(message), arena.allocator(), header.tag, payload[0..len]));
    const longer = try std.mem.concat(arena.allocator(), u8, &.{ payload, "\x00" });
    try testing.expectError(error.InvalidMessage, Protocol.decode(@TypeOf(message), arena.allocator(), header.tag, longer));
}

test "messages to the helper survive the way, and damaged ones are refused" {
    const servers = [_]MediaEngine.IceServer{.{ .uris = &.{ "turn:turn.example.org", "turns:turn.example.org" }, .username = "user", .credential = "synthetic" }};
    for ([_]MediaEngine.Command{
        .enumerate,
        .{ .select_device = .{ .kind = .camera, .id = "camera-1" } },
        .{ .open_peer = .{ .session = 7, .ice_servers = &servers, .relay_only = true, .camera = true } },
        .{ .remote_candidate = .{ .session = 7, .candidate = "candidate:1", .sdp_m_line_index = 3 } },
        .{ .remote_description = .{ .session = 7, .kind = .rollback, .sdp = "" } },
        .{ .install_media_key = .{ .session = 1, .participant = "@bob:matrix.test", .index = 255, .key = "synthetic" } },
    }) |command| try roundTrip(command);
    for ([_]MediaEngine.Event{
        .{ .devices = &.{.{ .kind = .speaker, .id = "s", .name = "Lautsprecher ü", .is_default = true }} },
        .{ .frame_ready = .{ .session = 1, .track = 2, .generation = std.math.maxInt(u64) } },
        .{ .active_speakers = .{ .session = 0, .speakers = &.{.{ .participant = "", .level = 100 }} } },
        .{ .closed = .{ .session = 1 } },
    }) |event| try roundTrip(event);

    // The layout must not change without a new version.
    const bytes = try Protocol.encode(testing.allocator, MediaEngine.Command{ .select_device = .{ .kind = .camera, .id = "ab" } });
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, "\x07\x00\x00\x00\x01\x01\x01\x00" ++ "\x02\x02\x00\x00\x00ab", bytes);

    for ([_]*const [8]u8{
        "\x01\x00\x04\x00\x01\x01\x00\x00", // Too long.
        "\x00\x00\x00\x00\x02\x01\x00\x00", // Of another version.
        "\x00\x00\x00\x00\x01\x09\x00\x00",
        "\x00\x00\x00\x00\x01\x01\x00\x01",
    }) |header| try testing.expectError(error.InvalidMessage, Protocol.header(header));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A list that claims more than it has, text that is none, and a tag that nobody knows.
    try testing.expectError(error.InvalidMessage, Protocol.decode(MediaEngine.Event, arena.allocator(), 0, "\xff\xff\xff\xff"));
    try testing.expectError(error.InvalidMessage, Protocol.decode(MediaEngine.Event, arena.allocator(), 1, "\x00\x01\x00\x00\x00\xff"));
    try testing.expectError(error.InvalidMessage, Protocol.decode(MediaEngine.Event, arena.allocator(), 200, ""));
    const long = try testing.allocator.alloc(u8, Protocol.max_payload + 1);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    try testing.expectError(error.InvalidMessage, Protocol.encode(testing.allocator, MediaEngine.Command{ .remote_description = .{ .session = 1, .kind = .offer, .sdp = long } }));
}

fn take(engine: MediaEngine) !MediaEngine.Event {
    var event: [1]MediaEngine.Event = undefined;
    return if (engine.drain(&event) == 1) event[0] else error.NoEvent;
}

test "the fake engine keeps its time, reports lost devices, and is silent when idle" {
    var fake: FakeEngine = undefined;
    try fake.start();
    defer fake.deinit();
    const engine = fake.engine();
    var wakes: usize = 0;
    fake.wake = .{ .ctx = &wakes, .func = struct {
        fn call(ctx: ?*anyopaque) void {
            const n: *usize = @ptrCast(@alignCast(ctx.?));
            n.* += 1;
        }
    }.call };
    fake.advance(60 * 60 * 1000);
    try testing.expectEqual(0, wakes);
    try testing.expectError(error.NoEvent, take(engine));

    fake.latency_ms = 50;
    try engine.submit(.enumerate);
    fake.advance(49);
    try testing.expectError(error.NoEvent, take(engine));
    fake.advance(1);
    try testing.expectEqual(5, (try take(engine)).devices.len);
    fake.latency_ms = 0;

    var devices: Devices = .{};
    defer devices.deinit();
    devices.update(fake.devices.items);
    try engine.submit(.{ .select_device = .{ .kind = .microphone, .id = "mic-2" } });
    try testing.expectEqualStrings("mic-2", devices.effective(.microphone, "mic-2"));
    fake.unplug(.microphone, "mic-2");
    const lost = (try take(engine)).device_lost;
    devices.remove(lost.kind, lost.id);
    try testing.expectEqualStrings("", devices.effective(.microphone, "mic-2"));
    try testing.expectError(error.DeviceLost, engine.submit(.{ .select_device = .{ .kind = .microphone, .id = "mic-2" } }));

    // What is not about the open session is refused.
    try testing.expectError(error.InvalidCommand, engine.submit(.{ .create_offer = .{ .session = 1 } }));
    try engine.submit(.{ .open_peer = .{ .session = 1 } });
    try testing.expectError(error.InvalidCommand, engine.submit(.{ .create_offer = .{ .session = 2 } }));
    try testing.expectError(error.InvalidCommand, engine.submit(.{ .remote_candidate = .{ .session = 1, .candidate = "candidate:1" } }));
    try testing.expect(fake.isCapturing());
    engine.shutdown(io);
    try testing.expect(!fake.isCapturing());
    try testing.expectError(error.Closed, engine.submit(.enumerate));
    try testing.expectError(error.NoEvent, take(engine));
}

test "without a helper native calls are unavailable, and closing twice is fine" {
    var native: NativeEngine = .{ .io = io };
    defer native.deinit();
    const engine = native.engine();
    try testing.expectError(error.Unavailable, engine.submit(.enumerate));
    try testing.expectError(error.Unavailable, engine.submit(.{ .connect_sfu = .{ .session = 1, .url = "wss://sfu.example.org", .token = "synthetic" } }));
    try testing.expectError(error.NoEvent, take(engine));
    try testing.expectEqual(null, engine.acquire(1));
    native.path = "/nonexistent/zatrix-rtc-peer";
    try testing.expectError(error.Unavailable, engine.submit(.{ .open_peer = .{ .session = 1 } }));
    try Sound.expectNoHelper();
    engine.shutdown(io);
    engine.shutdown(io);
    try testing.expectError(error.Closed, engine.submit(.enumerate));
    if (!NativeEngine.is_built) try testing.expectEqual(null, NativeEngine.findHelper(io, testing.allocator));
}

/// Runs a shell script in place of the helper until its first event, or fails.
fn withHelper(script: Text) !struct { native: *NativeEngine, tmp: std.testing.TmpDir, path: [:0]u8 } {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "helper", .data = script, .flags = .{ .permissions = .executable_file } });
    const path = try tmp.dir.realPathFileAlloc(io, "helper", testing.allocator);
    errdefer testing.allocator.free(path);
    const native = try testing.allocator.create(NativeEngine);
    native.* = .{ .io = io, .path = path };
    return .{ .native = native, .tmp = tmp, .path = path };
}

fn waitEvent(engine: MediaEngine) !MediaEngine.Event {
    for (0..4000) |_| {
        return take(engine) catch {
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
            continue;
        };
    }
    return error.Timeout;
}

test "a helper that crashes, lies or says nonsense ends the call and not the app" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const hello = "printf '\\000\\000\\000\\000\\001\\003\\000\\000'\n";
    for ([_]Text{
        "#!/bin/sh\nexit 1\n",
        "#!/bin/sh\nprintf 'garbage garbage garbage'\nsleep 60\n",
        "#!/bin/sh\n" ++ hello ++ "printf '\\377\\377\\377\\377\\001\\002\\000\\000'\nsleep 60\n",
        // What it gets is no event.
        "#!/bin/sh\n" ++ hello ++ "exec cat\n",
    }) |script| {
        var helper = try withHelper(script);
        defer {
            helper.native.deinit();
            testing.allocator.destroy(helper.native);
            testing.allocator.free(helper.path);
            helper.tmp.cleanup();
        }
        const engine = helper.native.engine();
        try engine.submit(.{ .open_peer = .{ .session = 5 } });
        const failed = (try waitEvent(engine)).failed;
        try testing.expectEqual(5, failed.session);
        try testing.expectEqual(.unavailable, failed.reason);
        try testing.expectError(error.Closed, engine.submit(.{ .create_offer = .{ .session = 5 } }));
    }
}

test "events of a helper arrive, and shutdown does not wait for one that hangs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // `connection` of session 5 with the state `connected`.
    var helper = try withHelper("#!/bin/sh\nprintf '\\000\\000\\000\\000\\001\\003\\000\\000\\011\\000\\000\\000\\001\\002\\005\\000\\005\\000\\000\\000\\000\\000\\000\\000\\001'\ntrap '' TERM\nsleep 60\n");
    defer {
        helper.native.deinit();
        testing.allocator.destroy(helper.native);
        testing.allocator.free(helper.path);
        helper.tmp.cleanup();
    }
    const engine = helper.native.engine();
    try engine.submit(.{ .open_peer = .{ .session = 5 } });
    const event = try waitEvent(engine);
    try testing.expectEqual(MediaEngine.ConnectionState.connected, event.connection.state);

    // A picture that the helper would put into the first mailbox.
    const box = &helper.native.mailboxes[1];
    const room = box.reserve(320, 240, 1280).?;
    @memset(room.pixels, 9);
    _ = box.commit(room);
    var lease = engine.acquire(0x101).?;
    try testing.expectEqual(9, lease.bgra[0]);
    lease.release();
    const before = std.Io.Timestamp.now(io, .awake);
    engine.shutdown(io);
    try testing.expect(before.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);
}

/// The next message that the host wrote, taken off the front of `written`.
fn nextEvent(arena: std.mem.Allocator, written: *Text) !MediaEngine.Event {
    if (written.len < Protocol.header_len) return error.NoEvent;
    const header = try Protocol.header(written.*[0..Protocol.header_len]);
    try testing.expectEqual(.event, header.kind);
    const payload = written.*[Protocol.header_len..][0..header.len];
    written.* = written.*[Protocol.header_len + header.len ..];
    return Protocol.decode(MediaEngine.Event, arena, header.tag, payload);
}

fn view(text: Text) c.zrtc_text {
    return .{ .ptr = text.ptr, .len = text.len };
}

/// A host of a helper in this process.
const TestHost = struct {
    memory: *align(FrameMailbox.alignment) [FrameMailbox.shared_len]u8,
    output: std.Io.Writer.Allocating,
    host: RtcHelperHost,
    callbacks: c.zrtc_host,

    fn create() !*TestHost {
        const self = try testing.allocator.create(TestHost);
        errdefer testing.allocator.destroy(self);
        // Fresh pages are zero and cost nothing until they are used, which `alloc` would do in Debug.
        const memory = std.heap.page_allocator.rawAlloc(FrameMailbox.shared_len, .fromByteUnits(FrameMailbox.alignment), 0) orelse return error.OutOfMemory;
        self.memory = @alignCast(memory[0..FrameMailbox.shared_len]);
        self.output = .init(testing.allocator);
        self.host = .{ .io = io, .output = &self.output.writer, .mailboxes = FrameMailbox.initShared(self.memory) };
        @memset(&self.host.event_buffer, 0);
        self.callbacks = self.host.host();
        return self;
    }

    fn destroy(self: *TestHost) void {
        self.output.deinit();
        std.heap.page_allocator.rawFree(self.memory, .fromByteUnits(FrameMailbox.alignment), 0);
        testing.allocator.destroy(self);
    }

    fn put(self: *TestHost, track: u64, shade: u8) !void {
        const pixels = self.callbacks.reserve_frame.?(self.callbacks.ctx, track, 16, 8, 80);
        if (pixels == null) return error.Dropped;
        @memset(pixels[0 .. 80 * 8], shade);
        self.callbacks.commit_frame.?(self.callbacks.ctx, 5, track);
    }
};

test "pictures of an adapter reach the app, with one message until it looks" {
    const helper = try TestHost.create();
    defer helper.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The app has a view of its own of the same memory.
    var app = FrameMailbox.initShared(helper.memory);

    try helper.put(0x103, 1);
    try helper.put(0x103, 2);
    var written: Text = helper.output.written();
    const ready = (try nextEvent(arena.allocator(), &written)).frame_ready;
    try testing.expectEqual(5, ready.session);
    try testing.expectEqual(0x103, ready.track);
    try testing.expectEqual(1, ready.generation);
    try testing.expectError(error.NoEvent, nextEvent(arena.allocator(), &written));
    var lease = app[3].acquire().?;
    try testing.expectEqual(16, lease.width);
    try testing.expectEqual(8, lease.height);
    try testing.expectEqual(80, lease.stride);
    try testing.expectEqual(80 * 8, lease.bgra.len);
    try testing.expect(std.mem.allEqual(u8, lease.bgra, 2));
    lease.release();

    // It looked, so it has to hear of the next one.
    helper.output.clearRetainingCapacity();
    try helper.put(0x103, 3);
    written = helper.output.written();
    try testing.expectEqual(3, (try nextEvent(arena.allocator(), &written)).frame_ready.generation);
    // Nobody will look at that picture any more, as another track has the mailbox now.
    try helper.put(0x203, 4);
    written = helper.output.written();
    _ = try nextEvent(arena.allocator(), &written);
    try testing.expectEqual(0x203, (try nextEvent(arena.allocator(), &written)).frame_ready.track);
    // Nor when the track starts again, as a second preview does.
    helper.output.clearRetainingCapacity();
    const text: c.zrtc_text = .{ .ptr = null, .len = 0 };
    helper.callbacks.track_added.?(helper.callbacks.ctx, 5, 0x203, c.ZRTC_TRACK_CAMERA, text, true, text);
    try helper.put(0x203, 5);
    written = helper.output.written();
    _ = (try nextEvent(arena.allocator(), &written)).track_added;
    try testing.expectEqual(5, (try nextEvent(arena.allocator(), &written)).frame_ready.generation);

    // Without a mailbox, too large, damaged, and twice without a commit.
    helper.output.clearRetainingCapacity();
    const reserve = helper.callbacks.reserve_frame.?;
    try testing.expect(reserve(helper.callbacks.ctx, FrameMailbox.shared_count, 16, 16, 64) == null);
    try testing.expect(reserve(helper.callbacks.ctx, 0, 4096, 4096, 4096 * 4) == null);
    try testing.expect(reserve(helper.callbacks.ctx, 0, 16, 16, 60) == null);
    helper.callbacks.commit_frame.?(helper.callbacks.ctx, 5, 0);
    helper.callbacks.commit_frame.?(helper.callbacks.ctx, 5, 0xff);
    try testing.expect(reserve(helper.callbacks.ctx, 0, 16, 16, 64) != null);
    try testing.expect(reserve(helper.callbacks.ctx, 0, 16, 16, 64) == null);
    try testing.expectEqual(0, helper.output.written().len);
}

test "events of an adapter arrive whole, and what is damaged never leaves the helper" {
    const helper = try TestHost.create();
    defer helper.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const host = &helper.callbacks;
    const none: c.zrtc_text = .{ .ptr = null, .len = 0 };

    const long = try arena.allocator().alloc(u8, Protocol.max_payload);
    @memset(long, 'a');
    host.local_description.?(host.ctx, 5, c.ZRTC_DESCRIPTION_OFFER, view(long));
    host.local_description.?(host.ctx, 5, 77, view("v=0"));
    host.participant_joined.?(host.ctx, 5, view("\xff"));
    host.local_candidate.?(host.ctx, 5, &.{ .candidate = view("a"), .sdp_mid = none, .sdp_m_line_index = std.math.maxInt(i64) });
    try testing.expectEqual(0, helper.output.written().len);
    try testing.expectEqual(null, std.mem.findScalar(u8, &helper.host.event_buffer, 'a'));

    // The largest that fits.
    host.local_description.?(host.ctx, 5, c.ZRTC_DESCRIPTION_ANSWER, view(long[0 .. Protocol.max_payload - 13]));
    host.local_candidate.?(host.ctx, 5, &.{ .candidate = view("a"), .sdp_mid = none, .sdp_m_line_index = -1 });
    host.local_candidate.?(host.ctx, 5, &.{ .candidate = none, .sdp_mid = view("0"), .sdp_m_line_index = 0 });
    host.devices.?(host.ctx, &[_]c.zrtc_device{
        .{ .kind = c.ZRTC_DEVICE_CAMERA, .id = view("\xff"), .name = none, .is_default = false },
        .{ .kind = c.ZRTC_DEVICE_SPEAKER, .id = view("s"), .name = view("Lautsprecher ü"), .is_default = true },
    }, 2);
    host.active_speakers.?(host.ctx, 5, &[_]c.zrtc_speaker{.{ .participant = view("@bob:matrix.test"), .level = 255 }}, 1);
    host.track_added.?(host.ctx, 5, 0x100, c.ZRTC_TRACK_SCREEN, view("@bob:matrix.test"), false, none);
    host.failed.?(host.ctx, 5, 77);
    var written: Text = helper.output.written();
    try testing.expectEqual(Protocol.max_payload - 13, (try nextEvent(arena.allocator(), &written)).local_description.sdp.len);
    for ([_]MediaEngine.Event{
        .{ .local_candidate = .{ .session = 5, .candidate = "a" } },
        .{ .local_candidate = .{ .session = 5, .candidate = "", .sdp_mid = "0", .sdp_m_line_index = 0 } },
        .{ .devices = &.{.{ .kind = .speaker, .id = "s", .name = "Lautsprecher ü", .is_default = true }} },
        .{ .active_speakers = .{ .session = 5, .speakers = &.{.{ .participant = "@bob:matrix.test", .level = 100 }} } },
        .{ .track_added = .{ .session = 5, .track = 0x100, .kind = .screen, .participant = "@bob:matrix.test" } },
        .{ .failed = .{ .session = 5, .reason = .unavailable } },
    }) |expected| try testing.expectEqualDeep(expected, try nextEvent(arena.allocator(), &written));
    try testing.expectError(error.NoEvent, nextEvent(arena.allocator(), &written));
    try testing.expectEqual(null, std.mem.findScalar(u8, &helper.host.event_buffer, 'a'));
}

/// Writes down what the host calls.
const Recorder = struct {
    log: std.ArrayList(u8) = .empty,

    fn note(ctx: ?*anyopaque, comptime format: Text, args: anytype) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        self.log.print(testing.allocator, format ++ "\n", args) catch @panic("OOM");
    }

    fn str(text: c.zrtc_text) Text {
        return text.ptr[0..text.len];
    }

    fn openPeer(ctx: ?*anyopaque, session: u64, options: [*c]const c.zrtc_peer_options) callconv(.c) void {
        const o = options.*;
        note(ctx, "open {d} {} {} {} {}", .{ session, o.relay_only, o.microphone, o.camera, o.video });
        for (o.ice_servers[0..o.ice_server_count]) |server| {
            for (server.uris[0..server.uri_count]) |uri| note(ctx, "uri {s}", .{str(uri)});
            note(ctx, "login {s} {s}", .{ str(server.username), str(server.credential) });
        }
    }

    fn remoteCandidate(ctx: ?*anyopaque, session: u64, candidate: [*c]const c.zrtc_candidate) callconv(.c) void {
        note(ctx, "candidate {d} {s} {} {d}", .{ session, str(candidate.*.candidate), candidate.*.sdp_mid.ptr == null, candidate.*.sdp_m_line_index });
    }

    fn installMediaKey(ctx: ?*anyopaque, session: u64, participant: c.zrtc_text, index: u8, key: c.zrtc_text) callconv(.c) void {
        note(ctx, "key {d} {s} {d} {s}", .{ session, str(participant), index, str(key) });
    }
};

test "an adapter gets decoded commands, and nothing of them stays in memory" {
    const helper = try TestHost.create();
    defer helper.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder: Recorder = .{};
    defer recorder.log.deinit(testing.allocator);
    var adapter = std.mem.zeroes(c.zrtc_adapter);
    adapter.ctx = &recorder;
    adapter.open_peer = Recorder.openPeer;
    adapter.remote_candidate = Recorder.remoteCandidate;
    adapter.install_media_key = Recorder.installMediaKey;

    // As many items as a message can have, to fill the buffer for decoding.
    const uris: [256]Text = @splat("");
    const many: [200]MediaEngine.IceServer = @splat(.{ .uris = &uris });
    var input: std.ArrayList(u8) = .empty;
    for ([_]MediaEngine.Command{
        .{ .open_peer = .{ .session = 7, .ice_servers = &.{.{ .uris = &.{ "turn:a", "turn:b" }, .username = "user", .credential = "synthetic" }}, .relay_only = true, .camera = true } },
        .{ .remote_candidate = .{ .session = 7, .candidate = "candidate:1", .sdp_m_line_index = 3 } },
        .{ .install_media_key = .{ .session = 7, .participant = "@bob:matrix.test", .index = 255, .key = "synthetic" } },
        // Without a function. Only the one that starts a call is answered.
        .{ .create_offer = .{ .session = 7 } },
        .{ .connect_sfu = .{ .session = 8, .url = "wss://sfu.example.org", .token = "synthetic" } },
        .{ .restart_ice = .{ .session = 7, .ice_servers = &many } },
    }) |command| try input.appendSlice(arena.allocator(), try Protocol.encode(arena.allocator(), command));
    try tmp.dir.writeFile(io, .{ .sub_path = "commands", .data = input.items });
    {
        const file = try tmp.dir.openFile(io, "commands", .{});
        defer file.close(io);
        try helper.host.run(file, &adapter);
    }
    try testing.expectEqualStrings(
        \\open 7 true true true false
        \\uri turn:a
        \\uri turn:b
        \\login user synthetic
        \\candidate 7 candidate:1 true 3
        \\key 7 @bob:matrix.test 255 synthetic
        \\
    , recorder.log.items);
    var written: Text = helper.output.written();
    const failed = (try nextEvent(arena.allocator(), &written)).failed;
    try testing.expectEqual(8, failed.session);
    try testing.expectEqual(.unavailable, failed.reason);
    try testing.expectError(error.NoEvent, nextEvent(arena.allocator(), &written));
    try testing.expectEqual(null, std.mem.find(u8, &helper.host.payload, "synthetic"));
    try testing.expectEqual(null, std.mem.find(u8, &helper.host.command_buffer, "synthetic"));

    // An event, a command nobody knows, and one with a part missing.
    for ([_]Text{ "\x00\x00\x00\x00\x01\x02\x00\x00", "\x00\x00\x00\x00\x01\x01\xff\x00", "\x01\x00\x00\x00\x01\x01\x04\x00x" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "commands", .data = bad });
        const file = try tmp.dir.openFile(io, "commands", .{});
        defer file.close(io);
        try testing.expectError(error.InvalidMessage, helper.host.run(file, &adapter));
    }
}

test "the real helper starts, lists devices, has no media yet, and ends with the app" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const path = try std.Io.Dir.cwd().realPathFileAlloc(io, rtc_peer_exe, testing.allocator);
    defer testing.allocator.free(path);
    var native: NativeEngine = .{ .io = io, .path = path };
    defer native.deinit();
    const engine = native.engine();
    try engine.submit(.enumerate);
    try testing.expectEqual(0, (try waitEvent(engine)).devices.len);
    try engine.submit(.{ .open_peer = .{ .session = 5, .ice_servers = &.{.{ .uris = &.{"turn:turn.example.org"}, .username = "user", .credential = "synthetic" }} } });
    const failed = (try waitEvent(engine)).failed;
    try testing.expectEqual(5, failed.session);
    try testing.expectEqual(.unavailable, failed.reason);
    // It is the answer of the helper, which still runs, and not that of an engine without one.
    try engine.submit(.{ .close = .{ .session = 5 } });
    try engine.submit(.enumerate);
    try testing.expectEqual(0, (try waitEvent(engine)).devices.len);
    engine.shutdown(io);
    try testing.expectError(error.NoEvent, take(engine));
}

test "the real helper refuses wrong arguments and damaged messages" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const file: std.Io.File = .{ .handle = try std.posix.memfd_create("zatrix-test", linux.MFD.CLOEXEC), .flags = .{ .nonblocking = false } };
    defer file.close(io);
    try file.setLength(io, FrameMailbox.shared_len);
    const small_file: std.Io.File = .{ .handle = try std.posix.memfd_create("zatrix-test", linux.MFD.CLOEXEC), .flags = .{ .nonblocking = false } };
    defer small_file.close(io);
    var buffers: [2][16]u8 = undefined;
    const handle = try std.fmt.bufPrint(&buffers[0], "{d}", .{file.handle});
    const small_handle = try std.fmt.bufPrint(&buffers[1], "{d}", .{small_file.handle});
    const enumerate = "\x00\x00\x00\x00\x01\x01\x00\x00";
    const devices = "\x04\x00\x00\x00\x01\x02\x00\x00" ++ "\x00\x00\x00\x00";
    for ([_]struct { args: []const Text, input: Text = "", code: u8, output: Text = "" }{
        .{ .args = &.{}, .code = 2 },
        .{ .args = &.{ "2", handle }, .code = 2 },
        .{ .args = &.{ "x", handle }, .code = 2 },
        .{ .args = &.{ "1", handle, "more" }, .code = 2 },
        .{ .args = &.{ "1", "x" }, .code = 3 },
        .{ .args = &.{ "1", "0" }, .code = 3 },
        .{ .args = &.{ "1", "987" }, .code = 3 },
        .{ .args = &.{ "1", small_handle }, .code = 3 },
        // The end of its input is the end of the app, also in the middle of a message.
        .{ .args = &.{ "1", handle }, .input = enumerate, .code = 0, .output = Protocol.hello ++ devices },
        .{ .args = &.{ "1", handle }, .input = enumerate ++ "\x09\x00", .code = 0, .output = Protocol.hello ++ devices },
        .{ .args = &.{ "1", handle }, .input = "garbage garbage", .code = 4, .output = &Protocol.hello },
        .{ .args = &.{ "1", handle }, .input = enumerate ++ "\x00\x00\x00\x00\x01\x01\x63\x00", .code = 4, .output = Protocol.hello ++ devices },
    }) |case| {
        var argv: std.ArrayList(Text) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.append(testing.allocator, rtc_peer_exe);
        try argv.appendSlice(testing.allocator, case.args);
        var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit, .inherit_files = &.{ file, small_file } });
        defer child.kill(io);
        // One that has refused its arguments reads nothing.
        child.stdin.?.writeStreamingAll(io, case.input) catch {};
        child.stdin.?.close(io);
        child.stdin = null;
        var buffer: [256]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &buffer);
        const output = try reader.interface.allocRemaining(testing.allocator, .limited(1024));
        defer testing.allocator.free(output);
        try testing.expectEqualStrings(case.output, output);
        try testing.expectEqual(std.process.Child.Term{ .exited = case.code }, try child.wait(io));
    }
}
