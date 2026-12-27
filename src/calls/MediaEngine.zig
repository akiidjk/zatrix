//! What captures, encodes, sends and plays the media of a call. This is the only part of a call that
//! touches devices and media sockets. One contract serves direct calls between two devices and the
//! rooms of a selective forwarding unit (SFU).
//!
//! The owner calls everything from one thread. Text in a `Command` is only borrowed for `submit`. Text
//! in an `Event` stays valid until the next `drain` or `shutdown`.
//!
//! The owner picks each `SessionId`, never zero and never again. Zero stands for what belongs to no
//! call, such as the local preview. Drop events of a session that is not the current one.
const std = @import("std");
const MediaEngine = @This();
const Text = []const u8;

pub const FrameLease = @import("FrameMailbox.zig").FrameLease;

ctx: *anyopaque,
vtable: *const VTable,

pub const SessionId = u64;
pub const TrackId = u64;
pub const DeviceKind = enum { microphone, speaker, camera };
pub const TrackKind = enum { microphone, camera, screen };

pub const Error = error{
    Unavailable,
    PermissionDenied,
    DeviceLost,
    InvalidCommand,
    QueueFull,
    OutOfMemory,
    Closed,
};

pub const VTable = struct {
    submit: *const fn (*anyopaque, Command) Error!void,
    /// Never blocks. Returns how many events it wrote.
    drain: *const fn (*anyopaque, []Event) usize,
    /// The newest frame of the track, unless an earlier call returned it.
    acquire: *const fn (*anyopaque, TrackId) ?FrameLease,
    /// Capture has stopped and all frames are wiped when this returns. No lease may be held.
    shutdown: *const fn (*anyopaque, std.Io) void,
};

/// Lets the engine ask from any thread for a `drain`. It must not call the engine itself.
pub const Wake = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (?*anyopaque) void = null,

    pub fn call(self: Wake) void {
        if (self.func) |func| func(self.ctx);
    }
};

/// The credentials are secret and short-lived.
pub const IceServer = struct { uris: []const Text, username: Text = "", credential: Text = "" };

pub const DescriptionKind = enum {
    offer,
    answer,
    /// Takes back the own offer that has no answer yet. Has no SDP.
    rollback,
};

pub const Command = union(enum) {
    /// Answered with `devices`.
    enumerate,
    /// An empty ID is the default of the system.
    select_device: struct { kind: DeviceKind, id: Text },
    /// Shows the camera, and the level of the microphone, only to the user. Uses session zero.
    preview: struct { enabled: bool },

    /// Opens the devices that are asked for, but sends nothing before `create_offer` or `create_answer`.
    open_peer: struct {
        session: SessionId,
        ice_servers: []const IceServer = &.{},
        /// Never reveals an address of this device to the peer.
        relay_only: bool = false,
        microphone: bool = true,
        camera: bool = false,
        /// Asks for the video of the peer, also with the own camera off.
        video: bool = false,
    },
    create_offer: struct { session: SessionId },
    create_answer: struct { session: SessionId },
    remote_description: struct { session: SessionId, kind: DescriptionKind, sdp: Text },
    /// An empty candidate ends the list.
    remote_candidate: Candidate,
    /// No servers means those of before.
    restart_ice: struct { session: SessionId, ice_servers: []const IceServer = &.{} },
    /// A track that is off releases its device.
    set_enabled: struct { session: SessionId, kind: TrackKind, enabled: bool },
    /// Stops both directions and leaves alone what `set_enabled` said.
    set_hold: struct { session: SessionId, held: bool },
    /// An empty source lets the system ask the user what to share.
    start_share: struct { session: SessionId, source: Text = "" },
    stop_share: struct { session: SessionId },

    /// The token is only valid for this SFU. It is never the Matrix access token.
    connect_sfu: struct { session: SessionId, url: Text, token: Text },
    disconnect_sfu: struct { session: SessionId },
    set_subscription: struct { session: SessionId, participant: Text, kind: TrackKind, subscribed: bool },
    install_media_key: struct { session: SessionId, participant: Text, index: u8, key: Text },

    close: struct { session: SessionId },
};

pub const Candidate = struct {
    session: SessionId,
    candidate: Text,
    sdp_mid: ?Text = null,
    sdp_m_line_index: ?u32 = null,
};

pub const Device = struct { kind: DeviceKind, id: Text, name: Text, is_default: bool = false };
pub const ConnectionState = enum { connecting, connected, disconnected, failed };
pub const FailureReason = enum { unavailable, media, negotiation, transport };
pub const EncryptionState = enum { ok, missing_key, failed };

/// `level` goes from 0 to 100.
pub const Speaker = struct { participant: Text, level: u8 };

pub const Event = union(enum) {
    /// All devices, also after one was plugged in.
    devices: []const Device,
    device_lost: struct { kind: DeviceKind, id: Text },
    /// The call goes on without this track.
    permission_denied: struct { session: SessionId, kind: TrackKind },

    local_description: struct { session: SessionId, kind: DescriptionKind, sdp: Text },
    local_candidate: Candidate,
    connection: struct { session: SessionId, state: ConnectionState },
    /// The owner has to send a new offer.
    negotiation_needed: struct { session: SessionId },
    /// The session is over.
    failed: struct { session: SessionId, reason: FailureReason },

    track_added: struct {
        session: SessionId,
        track: TrackId,
        kind: TrackKind,
        /// Empty for the peer of a direct call.
        participant: Text = "",
        is_local: bool = false,
        /// The name of its stream in the SDP.
        stream: Text = "",
    },
    track_removed: struct { session: SessionId, track: TrackId },
    /// At most one waits per track.
    frame_ready: struct { session: SessionId, track: TrackId, generation: u64 },

    participant_joined: struct { session: SessionId, participant: Text },
    participant_left: struct { session: SessionId, participant: Text },
    /// The preview reports the microphone here, without a participant.
    active_speakers: struct { session: SessionId, speakers: []const Speaker },
    encryption_status: struct { session: SessionId, participant: Text, state: EncryptionState },

    closed: struct { session: SessionId },

    /// Null for what belongs to no session.
    pub fn sessionOf(self: Event) ?SessionId {
        return switch (self) {
            .devices, .device_lost => null,
            inline else => |event| event.session,
        };
    }
};

pub fn submit(self: MediaEngine, command: Command) Error!void {
    return self.vtable.submit(self.ctx, command);
}

pub fn drain(self: MediaEngine, out: []Event) usize {
    return self.vtable.drain(self.ctx, out);
}

pub fn acquire(self: MediaEngine, track: TrackId) ?FrameLease {
    return self.vtable.acquire(self.ctx, track);
}

pub fn shutdown(self: MediaEngine, io: std.Io) void {
    self.vtable.shutdown(self.ctx, io);
}
