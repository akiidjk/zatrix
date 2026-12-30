//! A media engine for the tests. It has no socket, no device and no thread, and its clock only moves
//! with `advance`. Two of them can be peers, so pictures of one arrive at the other.
//!
//! It is as strict as WebRTC about the order of descriptions and candidates, so a caller that gets it
//! wrong sees `error.InvalidCommand`.
const std = @import("std");
const MediaEngine = @import("MediaEngine.zig");
const FrameMailbox = @import("FrameMailbox.zig");
const clone = @import("../client/Action.zig").clone;
const FakeEngine = @This();
const Text = []const u8;
const Command = MediaEngine.Command;
const Event = MediaEngine.Event;
const Error = MediaEngine.Error;
const TrackKind = MediaEngine.TrackKind;

const gpa = std.heap.c_allocator;
const track_count = 6;
const frame_capacity = 320 * 240 * 4;
const max_queued = 256;

const Queued = struct { due_ms: u64, arena: std.heap.ArenaAllocator, event: Event };

const Track = struct {
    id: MediaEngine.TrackId = 0,
    kind: TrackKind = .microphone,
    is_local: bool = false,
    mailbox: ?FrameMailbox = null,
    frame_waits: bool = false,
};

const Session = struct {
    id: MediaEngine.SessionId,
    signaling: enum { stable, have_local_offer, have_remote_offer } = .stable,
    has_remote: bool = false,
    has_local: bool = false,
    connected: bool = false,
    held: bool = false,
    relay_only: bool = false,
    has_relay: bool = false,
    remote_candidates: usize = 0,
    microphone: bool = false,
    camera: bool = false,
    video: bool = false,
    screen: bool = false,
    /// Reported as failed, so everything but its end is ignored.
    is_over: bool = false,
};

pub const Faults = struct {
    denied: std.EnumSet(TrackKind) = .empty,
    /// Refuses every description of the peer.
    negotiation: bool = false,
    /// The end of the candidates comes before them.
    reorder_candidates: bool = false,
    /// The next command fails so.
    submit: ?Error = null,
};

now_ms: u64 = 0,
/// How long an answer to a command takes.
latency_ms: u64 = 0,
faults: Faults = .{},
wake: MediaEngine.Wake = .{},
peer: ?*FakeEngine = null,
session: ?Session = null,
tracks: [track_count]Track = @splat(.{}),
next_track: MediaEngine.TrackId = 1,
offers: u32 = 0,
previewing: bool = false,
queue: std.ArrayList(Queued) = .empty,
/// Of the events that the last `drain` returned.
drained: std.ArrayList(std.heap.ArenaAllocator) = .empty,
/// What was asked for, for the tests.
log: std.ArrayList(std.meta.Tag(Command)) = .empty,
devices: std.ArrayList(MediaEngine.Device) = .empty,
selected: std.EnumMap(MediaEngine.DeviceKind, Text) = .{},
is_closed: bool = false,

pub fn start(self: *FakeEngine) !void {
    self.* = .{};
    try self.devices.appendSlice(gpa, &.{
        .{ .kind = .microphone, .id = "mic-1", .name = "Built-in microphone", .is_default = true },
        .{ .kind = .microphone, .id = "mic-2", .name = "Headset microphone" },
        .{ .kind = .speaker, .id = "speaker-1", .name = "Built-in speakers", .is_default = true },
        .{ .kind = .speaker, .id = "speaker-2", .name = "Headset" },
        .{ .kind = .camera, .id = "camera-1", .name = "Built-in camera", .is_default = true },
    });
}

pub fn deinit(self: *FakeEngine) void {
    self.stop();
    for (&self.tracks) |*track| if (track.mailbox) |mailbox| gpa.free(mailbox.memory);
    self.queue.deinit(gpa);
    self.drained.deinit(gpa);
    self.log.deinit(gpa);
    self.devices.deinit(gpa);
    if (self.peer) |peer| peer.peer = null;
    self.* = .{ .is_closed = true };
}

/// Pictures of one now arrive at the other, once both are connected.
pub fn link(self: *FakeEngine, other: *FakeEngine) void {
    self.peer = other;
    other.peer = self;
}

pub fn engine(self: *FakeEngine) MediaEngine {
    return .{ .ctx = self, .vtable = &.{ .submit = submit, .drain = drain, .acquire = acquire, .shutdown = shutdown } };
}

/// For `Controller.Opener`. Goes on after a `shutdown`, like a new one.
pub fn open(ctx: *anyopaque, _: std.Io, wake: MediaEngine.Wake) ?MediaEngine {
    const self: *FakeEngine = @ptrCast(@alignCast(ctx));
    self.wake = wake;
    self.is_closed = false;
    return self.engine();
}

pub fn count(self: *const FakeEngine, tag: std.meta.Tag(Command)) usize {
    return std.mem.countScalar(std.meta.Tag(Command), self.log.items, tag);
}

pub fn isCapturing(self: *const FakeEngine) bool {
    if (self.previewing) return true;
    const session = self.session orelse return false;
    return session.microphone or session.camera or session.screen;
}

pub fn trackOf(self: *const FakeEngine, kind: TrackKind, is_local: bool) ?MediaEngine.TrackId {
    return for (self.tracks) |track| {
        if (track.id != 0 and track.kind == kind and track.is_local == is_local) break track.id;
    } else null;
}

/// Whether any picture is left in memory.
pub fn hasPixels(self: *const FakeEngine) bool {
    return for (self.tracks) |track| {
        if (track.mailbox) |mailbox| if (!std.mem.allEqual(u8, mailbox.memory, 0)) break true;
    } else false;
}

pub fn advance(self: *FakeEngine, ms: u64) void {
    self.now_ms += ms;
    for (self.queue.items) |item| if (item.due_ms <= self.now_ms) return self.wake.call();
}

/// Reports any event, such as one of an SFU.
pub fn emit(self: *FakeEngine, event: Event) void {
    if (self.is_closed or self.queue.items.len >= max_queued) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const copy = clone(arena.allocator(), event) catch return arena.deinit();
    self.queue.append(gpa, .{ .due_ms = self.now_ms + self.latency_ms, .arena = arena, .event = copy }) catch return arena.deinit();
    if (self.latency_ms == 0) self.wake.call();
}

pub fn disconnect(self: *FakeEngine) void {
    const session = if (self.session) |*session| session else return;
    session.connected = false;
    self.emit(.{ .connection = .{ .session = session.id, .state = .disconnected } });
}

/// The network is back without a new negotiation.
pub fn reconnect(self: *FakeEngine) void {
    const session = if (self.session) |*session| session else return;
    session.connected = true;
    self.emit(.{ .connection = .{ .session = session.id, .state = .connected } });
}

pub fn unplug(self: *FakeEngine, kind: MediaEngine.DeviceKind, id: Text) void {
    for (self.devices.items, 0..) |device, index| if (device.kind == kind and std.mem.eql(u8, device.id, id)) {
        _ = self.devices.orderedRemove(index);
        break;
    };
    self.emit(.{ .device_lost = .{ .kind = kind, .id = id } });
    self.emit(.{ .devices = self.devices.items });
}

/// The camera or the screen has a new picture, filled with `shade`. False if nothing captures it.
pub fn capture(self: *FakeEngine, kind: TrackKind, width: u32, height: u32, shade: u8) bool {
    const id = self.trackOf(kind, true) orelse return false;
    self.publish(id, width, height, shade);
    const session = self.session orelse return true;
    if (!session.connected or session.held) return true;
    const peer = self.peer orelse return true;
    if (peer.session == null or !peer.session.?.connected) return true;
    if (peer.trackOf(kind, false)) |remote| peer.publish(remote, width, height, shade);
    return true;
}

/// A picture of a peer that is no `FakeEngine`.
pub fn receive(self: *FakeEngine, kind: TrackKind, width: u32, height: u32, shade: u8) bool {
    self.publish(self.trackOf(kind, false) orelse return false, width, height, shade);
    return true;
}

fn publish(self: *FakeEngine, id: MediaEngine.TrackId, width: u32, height: u32, shade: u8) void {
    const track = self.find(id) orelse return;
    const mailbox = if (track.mailbox) |*mailbox| mailbox else return;
    const reservation = mailbox.reserve(track.id, width, height, width * 4) orelse return;
    @memset(reservation.pixels, shade);
    var alpha: usize = 3;
    while (alpha < reservation.pixels.len) : (alpha += 4) reservation.pixels[alpha] = 0xff;
    const generation = mailbox.commit(reservation);
    if (track.frame_waits) return;
    track.frame_waits = true;
    self.emit(.{ .frame_ready = .{ .session = if (self.session) |session| session.id else 0, .track = id, .generation = generation } });
}

fn find(self: *FakeEngine, id: MediaEngine.TrackId) ?*Track {
    return for (&self.tracks) |*track| {
        if (track.id == id and id != 0) break track;
    } else null;
}

fn add(self: *FakeEngine, session: MediaEngine.SessionId, kind: TrackKind, is_local: bool) Error!void {
    if (self.trackOf(kind, is_local) != null) return;
    const track = for (&self.tracks) |*track| {
        if (track.id == 0) break track;
    } else return error.QueueFull;
    if (track.mailbox == null) {
        const memory = try gpa.alignedAlloc(u8, .fromByteUnits(FrameMailbox.alignment), FrameMailbox.sizeFor(frame_capacity));
        @memset(memory, 0);
        track.mailbox = .init(memory, frame_capacity);
    }
    track.* = .{ .id = self.next_track, .kind = kind, .is_local = is_local, .mailbox = track.mailbox };
    self.next_track += 1;
    self.emit(.{ .track_added = .{ .session = session, .track = track.id, .kind = kind, .is_local = is_local, .stream = if (kind == .screen) "fake-screen" else "fake-media" } });
}

fn drop(self: *FakeEngine, session: MediaEngine.SessionId, kind: TrackKind, is_local: bool) void {
    const track = self.find(self.trackOf(kind, is_local) orelse return).?;
    self.emit(.{ .track_removed = .{ .session = session, .track = track.id } });
    track.mailbox.?.wipe();
    track.* = .{ .mailbox = track.mailbox };
}

fn endSession(self: *FakeEngine) void {
    const session = self.session orelse return;
    for (std.enums.values(TrackKind)) |kind| for ([_]bool{ true, false }) |is_local| self.drop(session.id, kind, is_local);
    self.session = null;
    self.previewing = false;
}

fn stop(self: *FakeEngine) void {
    self.is_closed = true;
    self.endSession();
    for (&self.tracks) |*track| {
        if (track.mailbox) |*mailbox| mailbox.wipe();
        track.* = .{ .mailbox = track.mailbox };
    }
    self.previewing = false;
    for (self.queue.items) |*item| item.arena.deinit();
    self.queue.clearRetainingCapacity();
    self.forgetDrained();
}

fn forgetDrained(self: *FakeEngine) void {
    for (self.drained.items) |arena| arena.deinit();
    self.drained.clearRetainingCapacity();
}

fn shutdown(ctx: *anyopaque, _: std.Io) void {
    const self: *FakeEngine = @ptrCast(@alignCast(ctx));
    self.stop();
}

fn drain(ctx: *anyopaque, out: []Event) usize {
    const self: *FakeEngine = @ptrCast(@alignCast(ctx));
    self.forgetDrained();
    var taken: usize = 0;
    while (taken < out.len and self.queue.items.len > 0 and self.queue.items[0].due_ms <= self.now_ms) {
        self.drained.ensureUnusedCapacity(gpa, 1) catch break;
        const item = self.queue.orderedRemove(0);
        self.drained.appendAssumeCapacity(item.arena);
        if (item.event == .frame_ready) if (self.find(item.event.frame_ready.track)) |track| {
            track.frame_waits = false;
        };
        out[taken] = item.event;
        taken += 1;
    }
    return taken;
}

fn acquire(ctx: *anyopaque, id: MediaEngine.TrackId) ?MediaEngine.FrameLease {
    const self: *FakeEngine = @ptrCast(@alignCast(ctx));
    const track = self.find(id) orelse return null;
    return track.mailbox.?.acquire(id);
}

fn submit(ctx: *anyopaque, command: Command) Error!void {
    const self: *FakeEngine = @ptrCast(@alignCast(ctx));
    if (self.is_closed) return error.Closed;
    try self.log.append(gpa, command);
    if (self.faults.submit) |err| {
        self.faults.submit = null;
        return err;
    }
    switch (command) {
        .enumerate => return self.emit(.{ .devices = self.devices.items }),
        .select_device => |wanted| {
            // Keeps the text of its own list.
            const id = if (wanted.id.len == 0) "" else for (self.devices.items) |device| {
                if (device.kind == wanted.kind and std.mem.eql(u8, device.id, wanted.id)) break device.id;
            } else return error.DeviceLost;
            return self.selected.put(wanted.kind, id);
        },
        .preview => |wanted| {
            if (self.session != null) return error.InvalidCommand;
            self.previewing = wanted.enabled;
            if (!wanted.enabled) return self.drop(0, .camera, true);
            if (self.faults.denied.contains(.camera)) {
                self.emit(.{ .permission_denied = .{ .session = 0, .kind = .camera } });
            } else try self.add(0, .camera, true);
            return self.emit(.{ .active_speakers = .{ .session = 0, .speakers = &.{.{ .participant = "", .level = 40 }} } });
        },
        .open_peer => |peer| {
            if (self.session != null or peer.session == 0) return error.InvalidCommand;
            self.session = .{ .id = peer.session, .relay_only = peer.relay_only, .has_relay = hasRelay(peer.ice_servers), .video = peer.video };
            self.previewing = false;
            if (peer.microphone) try self.enable(.microphone);
            if (peer.camera) try self.enable(.camera);
            return;
        },
        .connect_sfu => |sfu| {
            if (self.session != null or sfu.session == 0) return error.InvalidCommand;
            self.session = .{ .id = sfu.session, .connected = true };
            return self.emit(.{ .connection = .{ .session = sfu.session, .state = .connected } });
        },
        inline else => |payload| {
            const current = self.session orelse return error.InvalidCommand;
            if (payload.session != current.id) return error.InvalidCommand;
        },
    }
    const session = &self.session.?;
    if (session.is_over and command != .close and command != .disconnect_sfu) return;
    switch (command) {
        .enumerate, .select_device, .preview, .open_peer, .connect_sfu => unreachable,
        .create_offer => {
            if (session.signaling != .stable) return error.InvalidCommand;
            session.signaling = .have_local_offer;
            self.describe(.offer);
        },
        .create_answer => {
            if (session.signaling != .have_remote_offer) return error.InvalidCommand;
            session.signaling = .stable;
            self.describe(.answer);
            self.settle();
        },
        .remote_description => |remote| {
            if (self.faults.negotiation) return self.giveUp(.negotiation);
            switch (remote.kind) {
                .rollback => {
                    if (session.signaling != .have_local_offer) return error.InvalidCommand;
                    session.signaling = .stable;
                    return;
                },
                .offer => {
                    if (session.signaling != .stable) return error.InvalidCommand;
                    session.signaling = .have_remote_offer;
                },
                .answer => {
                    if (session.signaling != .have_local_offer) return error.InvalidCommand;
                    session.signaling = .stable;
                },
            }
            if (!std.mem.startsWith(u8, remote.sdp, "v=0 fake")) return self.giveUp(.negotiation);
            session.has_remote = true;
            for (std.enums.values(TrackKind)) |kind| {
                if (std.mem.find(u8, remote.sdp, @tagName(kind)) != null) try self.add(session.id, kind, false) else self.drop(session.id, kind, false);
            }
            self.settle();
        },
        .remote_candidate => |candidate| {
            if (!session.has_remote) return error.InvalidCommand;
            if (candidate.candidate.len > 0) session.remote_candidates += 1;
            self.settle();
        },
        .restart_ice => |restart| {
            if (restart.ice_servers.len > 0) session.has_relay = hasRelay(restart.ice_servers);
            self.renegotiate();
        },
        .set_enabled => |track| {
            if (track.enabled) {
                try self.enable(track.kind);
            } else switch (track.kind) {
                .microphone => session.microphone = false,
                .camera => {
                    session.camera = false;
                    self.drop(session.id, .camera, true);
                },
                .screen => return error.InvalidCommand,
            }
            if (track.kind != .microphone) self.renegotiate();
        },
        .set_hold => |hold| {
            session.held = hold.held;
            self.renegotiate();
        },
        .start_share => {
            try self.enable(.screen);
            self.renegotiate();
        },
        .stop_share => {
            session.screen = false;
            self.drop(session.id, .screen, true);
            self.renegotiate();
        },
        .set_subscription, .install_media_key => {},
        .close, .disconnect_sfu => {
            const id = session.id;
            self.endSession();
            self.emit(.{ .closed = .{ .session = id } });
        },
    }
}

fn giveUp(self: *FakeEngine, reason: MediaEngine.FailureReason) void {
    const session = &self.session.?;
    session.is_over = true;
    self.emit(.{ .failed = .{ .session = session.id, .reason = reason } });
}

fn hasRelay(servers: []const MediaEngine.IceServer) bool {
    return for (servers) |server| {
        for (server.uris) |uri| if (std.mem.startsWith(u8, uri, "turn")) return true;
    } else false;
}

fn enable(self: *FakeEngine, kind: TrackKind) Error!void {
    const session = &self.session.?;
    if (self.faults.denied.contains(kind)) return self.emit(.{ .permission_denied = .{ .session = session.id, .kind = kind } });
    switch (kind) {
        inline else => |k| @field(session, @tagName(k)) = true,
    }
    try self.add(session.id, kind, true);
}

/// Before the first description there is nothing to renew.
fn renegotiate(self: *FakeEngine) void {
    const session = self.session.?;
    if (session.has_local) self.emit(.{ .negotiation_needed = .{ .session = session.id } });
}

fn describe(self: *FakeEngine, kind: MediaEngine.DescriptionKind) void {
    const session = &self.session.?;
    session.has_local = true;
    self.offers += 1;
    var buffer: [160]u8 = undefined;
    const sdp = std.fmt.bufPrint(&buffer, "v=0 fake {t} {d}{s}{s}{s}{s}", .{
        kind,
        self.offers,
        if (self.trackOf(.microphone, true) != null) " microphone" else "",
        if (session.camera) " camera" else "",
        if (session.screen) " screen" else "",
        if (session.camera or session.video) "\r\nm=video" else "",
    }) catch unreachable;
    self.emit(.{ .local_description = .{ .session = session.id, .kind = kind, .sdp = sdp } });
    const lines = [_]Text{ "candidate:1 udp 192.0.2.1", "candidate:2 udp 192.0.2.2", "" };
    for (0..lines.len) |i| {
        const line = lines[if (self.faults.reorder_candidates) lines.len - 1 - i else i];
        self.emit(.{ .local_candidate = .{ .session = session.id, .candidate = line, .sdp_mid = "0", .sdp_m_line_index = 0 } });
    }
}

fn settle(self: *FakeEngine) void {
    const session = &self.session.?;
    if (session.connected or session.signaling != .stable or !session.has_local or !session.has_remote or session.remote_candidates == 0) return;
    if (session.relay_only and !session.has_relay) return self.giveUp(.transport);
    session.connected = true;
    self.emit(.{ .connection = .{ .session = session.id, .state = .connecting } });
    self.emit(.{ .connection = .{ .session = session.id, .state = .connected } });
}
