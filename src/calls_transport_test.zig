//! The frame mailbox, the messages to the media helper, and both media engines.
const std = @import("std");
const builtin = @import("builtin");
const MediaEngine = @import("calls/MediaEngine.zig");
const FrameMailbox = @import("calls/FrameMailbox.zig");
const Protocol = @import("calls/Protocol.zig");
const FakeEngine = @import("calls/FakeEngine.zig");
const NativeEngine = @import("calls/NativeEngine.zig");
const Devices = @import("calls/Devices.zig");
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

    // The layout is that of protocol.h.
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
