//! The side of a media helper that is not media: it reads commands from Zatrix, sends events, and puts
//! pictures into the shared memory. `native/rtc/common/adapter.h` is its border to the adapter that has the
//! media, which knows neither the messages of `Protocol` nor the layout of `FrameMailbox`.
//!
//! Commands have credentials and events have addresses, so all of them stay in two buffers that are
//! wiped after each message.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("rtc_adapter");
const FrameMailbox = @import("FrameMailbox.zig");
const MediaEngine = @import("MediaEngine.zig");
const Protocol = @import("Protocol.zig");
const RtcHelperHost = @This();
const Io = std.Io;
const Text = []const u8;
const Memory = *align(FrameMailbox.alignment) [FrameMailbox.shared_len]u8;

io: Io,
/// Has no buffer of its own that would keep a message.
output: *Io.Writer,
mailboxes: [FrameMailbox.shared_count]FrameMailbox,
/// What `reserveFrame` gave out. The adapter uses each mailbox from one thread at a time.
reserved: [FrameMailbox.shared_count]?FrameMailbox.Reservation = @splat(null),
/// The track that last had a picture in the mailbox.
shown: [FrameMailbox.shared_count]?MediaEngine.TrackId = @splat(null),
/// For `event_buffer` and `output`.
mutex: Io.Mutex = .init,
/// An encoded event. A list grows by up to half more than it needs.
event_buffer: [2 * (Protocol.header_len + Protocol.max_payload)]u8 = undefined,
payload: [Protocol.max_payload]u8 = undefined,
/// A decoded command and its copy for C. An item takes at most four times its bytes in the message, in each.
command_buffer: [8 * Protocol.max_payload + 4096]u8 align(16) = undefined,

comptime {
    std.debug.assert(c.ZRTC_TRACK_SLOTS == FrameMailbox.shared_count);
    for (.{
        .{ MediaEngine.DeviceKind, "ZRTC_DEVICE_" },
        .{ MediaEngine.TrackKind, "ZRTC_TRACK_" },
        .{ MediaEngine.DescriptionKind, "ZRTC_DESCRIPTION_" },
        .{ MediaEngine.ConnectionState, "ZRTC_CONNECTION_" },
        .{ MediaEngine.FailureReason, "ZRTC_FAILURE_" },
        .{ MediaEngine.EncryptionState, "ZRTC_ENCRYPTION_" },
    }) |pair| for (std.enums.values(pair[0])) |value| {
        var name = @tagName(value)[0..].*;
        for (&name) |*letter| letter.* = std.ascii.toUpper(letter.*);
        std.debug.assert(@field(c, pair[1] ++ name) == @backingInt(value));
    };
}

/// Maps the memory that Zatrix shares, which `argument` names. It stays until the process ends.
pub fn mapFrames(argument: Text) !Memory {
    // ponytail: macOS and Windows have no shared memory in `NativeEngine.zig` yet. Add both sides together.
    if (builtin.os.tag != .linux) return error.Unsupported;
    const linux = std.os.linux;
    const handle = try std.fmt.parseInt(linux.fd_t, argument, 10);
    if (handle <= linux.STDERR_FILENO) return error.InvalidHandle;
    // Memory past the end would crash with the first picture. An error is a negative number here.
    const len: isize = @bitCast(linux.lseek(handle, 0, linux.SEEK.END));
    if (len < FrameMailbox.shared_len) return error.InvalidHandle;
    defer _ = linux.close(handle);
    const memory = try std.posix.mmap(null, FrameMailbox.shared_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, handle, 0);
    return @alignCast(memory[0..FrameMailbox.shared_len]);
}

/// The adapter may use the result until its `destroy` returned.
pub fn host(self: *RtcHelperHost) c.zrtc_host {
    return .{
        .ctx = self,
        .devices = devices,
        .device_lost = deviceLost,
        .permission_denied = permissionDenied,
        .local_description = localDescription,
        .local_candidate = localCandidate,
        .connection = connection,
        .negotiation_needed = negotiationNeeded,
        .failed = failed,
        .track_added = trackAdded,
        .track_removed = trackRemoved,
        .participant_joined = participantJoined,
        .participant_left = participantLeft,
        .active_speakers = activeSpeakers,
        .encryption_status = encryptionStatus,
        .closed = closed,
        .reserve_frame = reserveFrame,
        .commit_frame = commitFrame,
    };
}

/// The first message of a helper.
pub fn sayHello(self: *RtcHelperHost) void {
    self.send(&Protocol.hello);
}

/// Hands commands to the adapter until Zatrix is gone, or sends something that is not a command.
pub fn run(self: *RtcHelperHost, input: Io.File, adapter: *const c.zrtc_adapter) error{InvalidMessage}!void {
    while (true) {
        var bytes: [Protocol.header_len]u8 = undefined;
        if (!readExactly(self.io, input, &bytes)) return;
        const header = try Protocol.header(&bytes);
        if (header.kind != .command) return error.InvalidMessage;
        const payload = self.payload[0..header.len];
        defer std.crypto.secureZero(u8, payload);
        if (!readExactly(self.io, input, payload)) return;
        var fixed: std.heap.FixedBufferAllocator = .init(&self.command_buffer);
        defer std.crypto.secureZero(u8, self.command_buffer[0..fixed.end_index]);
        const command = Protocol.decode(MediaEngine.Command, fixed.allocator(), header.tag, payload) catch return error.InvalidMessage;
        self.dispatch(adapter, fixed.allocator(), command) catch return error.InvalidMessage;
    }
}

/// False if there is no more.
fn readExactly(io: Io, input: Io.File, buffer: []u8) bool {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const n = input.readStreaming(io, &.{buffer[filled..]}) catch return false;
        if (n == 0) return false;
        filled += n;
    }
    return true;
}

fn dispatch(self: *RtcHelperHost, adapter: *const c.zrtc_adapter, arena: std.mem.Allocator, command: MediaEngine.Command) !void {
    const ctx = adapter.ctx;
    switch (command) {
        .enumerate => if (adapter.enumerate) |call| call(ctx),
        .select_device => |v| if (adapter.select_device) |call| call(ctx, @backingInt(v.kind), toC(v.id)),
        .preview => |v| if (adapter.preview) |call| call(ctx, v.enabled),
        .open_peer => |v| {
            const call = adapter.open_peer orelse return self.refuse(v.session);
            const servers = try serversToC(arena, v.ice_servers);
            call(ctx, v.session, &.{
                .ice_servers = servers.ptr,
                .ice_server_count = servers.len,
                .relay_only = v.relay_only,
                .microphone = v.microphone,
                .camera = v.camera,
                .video = v.video,
            });
        },
        .create_offer => |v| if (adapter.create_offer) |call| call(ctx, v.session),
        .create_answer => |v| if (adapter.create_answer) |call| call(ctx, v.session),
        .remote_description => |v| if (adapter.remote_description) |call| call(ctx, v.session, @backingInt(v.kind), toC(v.sdp)),
        .remote_candidate => |v| if (adapter.remote_candidate) |call| call(ctx, v.session, &.{
            .candidate = toC(v.candidate),
            .sdp_mid = if (v.sdp_mid) |mid| toC(mid) else .{ .ptr = null, .len = 0 },
            .sdp_m_line_index = v.sdp_m_line_index orelse -1,
        }),
        .restart_ice => |v| if (adapter.restart_ice) |call| {
            const servers = try serversToC(arena, v.ice_servers);
            call(ctx, v.session, servers.ptr, servers.len);
        },
        .set_enabled => |v| if (adapter.set_enabled) |call| call(ctx, v.session, @backingInt(v.kind), v.enabled),
        .set_hold => |v| if (adapter.set_hold) |call| call(ctx, v.session, v.held),
        .start_share => |v| if (adapter.start_share) |call| call(ctx, v.session, toC(v.source)),
        .stop_share => |v| if (adapter.stop_share) |call| call(ctx, v.session),
        .connect_sfu => |v| if (adapter.connect_sfu) |call| call(ctx, v.session, toC(v.url), toC(v.token)) else self.refuse(v.session),
        .disconnect_sfu => |v| if (adapter.disconnect_sfu) |call| call(ctx, v.session),
        .set_subscription => |v| if (adapter.set_subscription) |call| call(ctx, v.session, toC(v.participant), @backingInt(v.kind), v.subscribed),
        .install_media_key => |v| if (adapter.install_media_key) |call| call(ctx, v.session, toC(v.participant), v.index, toC(v.key)),
        .close => |v| if (adapter.close) |call| call(ctx, v.session),
    }
}

/// A call must not wait for a session that nobody opens.
fn refuse(self: *RtcHelperHost, session: MediaEngine.SessionId) void {
    self.emit(.{ .failed = .{ .session = session, .reason = .unavailable } });
}

fn toC(text: Text) c.zrtc_text {
    return .{ .ptr = text.ptr, .len = text.len };
}

fn serversToC(arena: std.mem.Allocator, servers: []const MediaEngine.IceServer) ![]c.zrtc_ice_server {
    const out = try arena.alloc(c.zrtc_ice_server, servers.len);
    for (out, servers) |*to, from| {
        const uris = try arena.alloc(c.zrtc_text, from.uris.len);
        for (uris, from.uris) |*uri, text| uri.* = toC(text);
        to.* = .{ .uris = uris.ptr, .uri_count = uris.len, .username = toC(from.username), .credential = toC(from.credential) };
    }
    return out;
}

/// From any thread. Drops what Zatrix would end the helper for.
fn emit(self: *RtcHelperHost, event: MediaEngine.Event) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.emitLocked(event);
}

fn emitLocked(self: *RtcHelperHost, event: MediaEngine.Event) void {
    var fixed: std.heap.FixedBufferAllocator = .init(&self.event_buffer);
    defer std.crypto.secureZero(u8, self.event_buffer[0..fixed.end_index]);
    const bytes = Protocol.encode(fixed.allocator(), event) catch return;
    self.write(bytes);
}

fn send(self: *RtcHelperHost, bytes: []const u8) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.write(bytes);
}

fn write(self: *RtcHelperHost, bytes: []const u8) void {
    self.output.writeAll(bytes) catch exitNow();
    self.output.flush() catch exitNow();
}

/// Zatrix is gone, and nothing may capture any longer. Other threads still run, so the adapter must not clean up.
fn exitNow() noreturn {
    if (builtin.link_libc) std.c._exit(0);
    std.process.exit(0);
}

const Invalid = error{InvalidMessage};

fn textOf(text: c.zrtc_text) Invalid!Text {
    if (text.len == 0) return "";
    if (text.len > Protocol.max_payload or text.ptr == null) return error.InvalidMessage;
    const bytes = text.ptr[0..text.len];
    return if (std.unicode.utf8ValidateSlice(bytes)) bytes else error.InvalidMessage;
}

fn enumOf(comptime E: type, value: anytype) Invalid!E {
    return std.enums.fromInt(E, value) orelse error.InvalidMessage;
}

fn of(ctx: ?*anyopaque) *RtcHelperHost {
    return @ptrCast(@alignCast(ctx.?));
}

fn devices(ctx: ?*anyopaque, list: [*c]const c.zrtc_device, count: usize) callconv(.c) void {
    var out: [Protocol.max_items]MediaEngine.Device = undefined;
    var len: usize = 0;
    for (0..count) |index| {
        if (len == out.len) break;
        const device = list[index];
        // One with a strange name must not hide the others.
        out[len] = .{
            .kind = enumOf(MediaEngine.DeviceKind, device.kind) catch continue,
            .id = textOf(device.id) catch continue,
            .name = textOf(device.name) catch continue,
            .is_default = device.is_default,
        };
        len += 1;
    }
    of(ctx).emit(.{ .devices = out[0..len] });
}

fn deviceLost(ctx: ?*anyopaque, kind: c.zrtc_device_kind, id: c.zrtc_text) callconv(.c) void {
    of(ctx).emit(.{ .device_lost = .{ .kind = enumOf(MediaEngine.DeviceKind, kind) catch return, .id = textOf(id) catch return } });
}

fn permissionDenied(ctx: ?*anyopaque, session: u64, kind: c.zrtc_track_kind) callconv(.c) void {
    of(ctx).emit(.{ .permission_denied = .{ .session = session, .kind = enumOf(MediaEngine.TrackKind, kind) catch return } });
}

fn localDescription(ctx: ?*anyopaque, session: u64, kind: c.zrtc_description_kind, sdp: c.zrtc_text) callconv(.c) void {
    of(ctx).emit(.{ .local_description = .{
        .session = session,
        .kind = enumOf(MediaEngine.DescriptionKind, kind) catch return,
        .sdp = textOf(sdp) catch return,
    } });
}

fn localCandidate(ctx: ?*anyopaque, session: u64, candidate: [*c]const c.zrtc_candidate) callconv(.c) void {
    const index = candidate.*.sdp_m_line_index;
    of(ctx).emit(.{ .local_candidate = .{
        .session = session,
        .candidate = textOf(candidate.*.candidate) catch return,
        .sdp_mid = if (candidate.*.sdp_mid.ptr == null) null else textOf(candidate.*.sdp_mid) catch return,
        .sdp_m_line_index = if (index < 0) null else std.math.cast(u32, index) orelse return,
    } });
}

fn connection(ctx: ?*anyopaque, session: u64, state: c.zrtc_connection_state) callconv(.c) void {
    of(ctx).emit(.{ .connection = .{ .session = session, .state = enumOf(MediaEngine.ConnectionState, state) catch return } });
}

fn negotiationNeeded(ctx: ?*anyopaque, session: u64) callconv(.c) void {
    of(ctx).emit(.{ .negotiation_needed = .{ .session = session } });
}

fn failed(ctx: ?*anyopaque, session: u64, reason: c.zrtc_failure_reason) callconv(.c) void {
    // The end of a session must arrive, whatever the reason is.
    of(ctx).emit(.{ .failed = .{ .session = session, .reason = enumOf(MediaEngine.FailureReason, reason) catch .unavailable } });
}

fn trackAdded(ctx: ?*anyopaque, session: u64, track: u64, kind: c.zrtc_track_kind, participant: c.zrtc_text, is_local: bool, stream: c.zrtc_text) callconv(.c) void {
    of(ctx).emit(.{ .track_added = .{
        .session = session,
        .track = track,
        .kind = enumOf(MediaEngine.TrackKind, kind) catch return,
        .participant = textOf(participant) catch return,
        .is_local = is_local,
        .stream = textOf(stream) catch return,
    } });
}

fn trackRemoved(ctx: ?*anyopaque, session: u64, track: u64) callconv(.c) void {
    const self = of(ctx);
    const index: usize = @intCast(track & 0xff);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    // A later track with the same ID (such as a restarted preview) must notify even if an older picture was never read.
    if (index < self.shown.len and self.shown[index] == track) self.shown[index] = null;
    self.emitLocked(.{ .track_removed = .{ .session = session, .track = track } });
}

fn participantJoined(ctx: ?*anyopaque, session: u64, participant: c.zrtc_text) callconv(.c) void {
    of(ctx).emit(.{ .participant_joined = .{ .session = session, .participant = textOf(participant) catch return } });
}

fn participantLeft(ctx: ?*anyopaque, session: u64, participant: c.zrtc_text) callconv(.c) void {
    of(ctx).emit(.{ .participant_left = .{ .session = session, .participant = textOf(participant) catch return } });
}

fn activeSpeakers(ctx: ?*anyopaque, session: u64, list: [*c]const c.zrtc_speaker, count: usize) callconv(.c) void {
    var out: [Protocol.max_items]MediaEngine.Speaker = undefined;
    const len = @min(count, out.len);
    for (out[0..len], 0..) |*speaker, index| {
        speaker.* = .{ .participant = textOf(list[index].participant) catch return, .level = @min(list[index].level, 100) };
    }
    of(ctx).emit(.{ .active_speakers = .{ .session = session, .speakers = out[0..len] } });
}

fn encryptionStatus(ctx: ?*anyopaque, session: u64, participant: c.zrtc_text, state: c.zrtc_encryption_state) callconv(.c) void {
    of(ctx).emit(.{ .encryption_status = .{
        .session = session,
        .participant = textOf(participant) catch return,
        .state = enumOf(MediaEngine.EncryptionState, state) catch return,
    } });
}

fn closed(ctx: ?*anyopaque, session: u64) callconv(.c) void {
    of(ctx).emit(.{ .closed = .{ .session = session } });
}

fn reserveFrame(ctx: ?*anyopaque, track: u64, width: u32, height: u32, stride: u32) callconv(.c) [*c]u8 {
    const self = of(ctx);
    const index: usize = @intCast(track & 0xff);
    // A second one without a commit would lose the slot of the first.
    if (index >= self.mailboxes.len or self.reserved[index] != null) return null;
    const room = self.mailboxes[index].reserve(track, width, height, stride) orelse return null;
    self.reserved[index] = room;
    return room.pixels.ptr;
}

fn commitFrame(ctx: ?*anyopaque, session: u64, track: u64) callconv(.c) void {
    const self = of(ctx);
    const index: usize = @intCast(track & 0xff);
    if (index >= self.mailboxes.len) return;
    const room = self.reserved[index] orelse return;
    self.reserved[index] = null;
    const generation = self.mailboxes[index].commit(room);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    // Zatrix still has a message to read for the older picture, unless that one is of another or removed track.
    if (self.mailboxes[index].hasOlder() and self.shown[index] == track) return;
    self.shown[index] = track;
    self.emitLocked(.{ .frame_ready = .{ .session = session, .track = track, .generation = generation } });
}
