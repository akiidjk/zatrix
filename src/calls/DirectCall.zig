//! One call between two users: the rules of `m.call.*` version 1 with several devices on both sides,
//! glare, candidates that come early and renegotiation.
//!
//! It is a pure state machine. It has no clock, no random source, no socket and no device: every input
//! brings the time, and `effects` says what the owner has to do, in order. An input clears the effects of
//! the one before, and what they point to.
//!
//! Descriptions and candidates have network addresses, so they are never logged and wiped at the end.
const std = @import("std");
const matrix = @import("matrix");
const MediaEngine = @import("MediaEngine.zig");
const clone = @import("../client/Action.zig").clone;
const calls = matrix.calls;
const DirectCall = @This();
const Text = []const u8;
const gpa = @import("../session.zig").zeroing_gpa;

/// How long the other side may ring. The specification asks for at least 90 seconds.
pub const invite_lifetime_ms = 90_000;
/// No invite rings longer, whatever it says.
const max_ring_ms = 120_000;
/// Includes the time that the user needs to allow the devices.
const prepare_ms = 60_000;
const connect_ms = 45_000;
const reconnect_ms = 30_000;
/// A short loss often ends by itself.
const restart_ms = 2_000;
const negotiate_lifetime_ms = 30_000;
/// Collects candidates, so that not each of them is an event.
const flush_ms = 200;
const max_early_candidates = 128;
const max_candidate_bytes = 2048;

pub const State = enum {
    idle,
    /// Before the own invite is sent.
    preparing,
    outgoing_ringing,
    incoming_ringing,
    connecting,
    active,
    held,
    reconnecting,
    ended,
};

pub const EndReason = enum {
    local_hangup,
    remote_hangup,
    rejected,
    missed,
    invite_timeout,
    answered_elsewhere,
    glare,
    media_failed,
    connection_failed,
    encryption_unavailable,
};

pub const Ring = enum { none, incoming, outgoing };

pub const Effect = union(enum) {
    /// Answer with `turn`.
    fetch_turn,
    media: MediaEngine.Command,
    /// Send to `room_id`, in order.
    signal: calls.Content,
    ring: Ring,
    ended: EndReason,
};

pub const Error = error{OutOfMemory};

pub const Place = struct {
    room_id: Text,
    own_user: Text,
    peer: Text,
    call_id: Text,
    video: bool = false,
    /// Only counts for a video call.
    camera: bool = true,
    relay_only: bool = false,
};

/// An event of a room, once it is decrypted and known not to be old.
pub const Received = struct {
    room_id: Text,
    own_user: Text,
    sender: Text,
    call: calls.Call,
    /// `unsigned.age`.
    age_ms: i64 = 0,
    /// For a call that this one starts.
    relay_only: bool = false,
};

/// Of this device in all its calls.
party_id: Text,
effects: std.ArrayList(Effect) = .empty,
/// What the effects point to.
scratch: std.heap.ArenaAllocator = .init(gpa),
/// What the call needs to its end.
arena: std.heap.ArenaAllocator = .init(gpa),

state: State = .idle,
reason: ?EndReason = null,
/// Of the media engine. Grows with each call.
session: MediaEngine.SessionId = 0,
call_id: Text = "",
room_id: Text = "",
own_user: Text = "",
peer: Text = "",
is_outgoing: bool = false,
/// The invite is for a video call.
video: bool = false,
relay_only: bool = false,
/// The device that the call is with, once that is decided.
remote_party: ?Text = null,

muted: bool = false,
camera_on: bool = false,
held: bool = false,
sharing: bool = false,
remote_muted: bool = false,
remote_camera_off: bool = false,
/// The peer said what it sends, and a screen is not part of it. Its last picture may still be there.
remote_screen_off: bool = false,
/// When the media first connected, and when the call ended.
started_ms: ?u64 = null,
ended_ms: ?u64 = null,

servers: []const MediaEngine.IceServer = &.{},
is_open: bool = false,
/// The invite or the answer is out.
is_announced: bool = false,
is_answered: bool = false,
has_remote: bool = false,
remote_offer: Text = "",
early: std.ArrayList(Early) = .empty,
local: std.ArrayList(calls.Candidate) = .empty,
media_stream: Text = "",
screen_stream: Text = "",
/// Of the peer, as it named them last.
remote_media_stream: Text = "",
remote_screen_stream: Text = "",

/// `create_offer` runs.
making_offer: bool = false,
/// An own offer waits for its answer.
offer_until: ?u64 = null,
/// The offer being made lost to one of the peer.
discards_offer: bool = false,
wants_offer: bool = false,

deadline: ?u64 = null,
flush_at: ?u64 = null,
restart_at: ?u64 = null,

const Early = struct { party: Text, candidate: calls.Candidate };

pub const GlareDecision = calls.GlareDecision;
pub const resolveGlare = calls.resolveGlare;
pub const isForUser = calls.isForUser;
pub const matchesParty = calls.matchesParty;

pub fn deinit(self: *DirectCall) void {
    self.effects.deinit(gpa);
    self.scratch.deinit();
    self.arena.deinit();
    self.* = .{ .party_id = self.party_id, .session = self.session };
}

/// Neither idle nor over.
pub fn isLive(self: *const DirectCall) bool {
    return self.state != .idle and self.state != .ended;
}

pub fn isRinging(self: *const DirectCall) bool {
    return self.state == .incoming_ringing;
}

/// The media is there or was.
pub fn isConnected(self: *const DirectCall) bool {
    return switch (self.state) {
        .active, .held, .reconnecting => true,
        else => false,
    };
}

/// When to call `tick`. Null while nothing waits for the time.
pub fn nextDeadline(self: *const DirectCall) ?u64 {
    var next: ?u64 = null;
    for ([_]?u64{ self.deadline, self.flush_at, self.restart_at, self.offer_until }) |at| if (at) |time| {
        next = @min(next orelse time, time);
    };
    return next;
}

fn begin(self: *DirectCall) void {
    self.effects.clearRetainingCapacity();
    _ = self.scratch.reset(.free_all);
}

fn effect(self: *DirectCall, next: Effect) Error!void {
    try self.effects.append(gpa, next);
}

fn keep(self: *DirectCall, text: Text) Error!Text {
    return self.arena.allocator().dupe(u8, text);
}

fn signal(self: *DirectCall, message: calls.Content.Message) Error!void {
    // The ID outlives this call, which another may follow in the same step.
    try self.effect(.{ .signal = .{ .call_id = try self.scratch.allocator().dupe(u8, self.call_id), .party_id = self.party_id, .message = message } });
}

/// Forgets the last call. The effects of this step stay.
fn reset(self: *DirectCall) void {
    self.arena.deinit();
    self.* = .{ .party_id = self.party_id, .session = self.session, .effects = self.effects, .scratch = self.scratch };
}

/// Forgets a call that is over.
pub fn dismiss(self: *DirectCall) void {
    self.begin();
    if (self.state == .ended) self.reset();
}

pub fn place(self: *DirectCall, now_ms: u64, wanted: Place) Error!void {
    self.begin();
    if (self.isLive()) return;
    self.reset();
    try self.identify(wanted.room_id, wanted.own_user, wanted.peer, wanted.call_id);
    self.is_outgoing = true;
    self.video = wanted.video;
    self.camera_on = wanted.video and wanted.camera;
    self.relay_only = wanted.relay_only;
    self.state = .preparing;
    self.deadline = now_ms + prepare_ms;
    try self.effect(.fetch_turn);
}

fn identify(self: *DirectCall, room_id: Text, own_user: Text, peer: Text, call_id: Text) Error!void {
    self.session += 1;
    self.room_id = try self.keep(room_id);
    self.own_user = try self.keep(own_user);
    self.peer = try self.keep(peer);
    self.call_id = try self.keep(call_id);
}

/// The answer to `fetch_turn`, or newer credentials during the call. An empty list if there are none.
pub fn turn(self: *DirectCall, now_ms: u64, servers: []const MediaEngine.IceServer) Error!void {
    self.begin();
    if (!self.isLive()) return;
    self.servers = try clone(self.arena.allocator(), servers);
    if (self.is_open or self.state == .incoming_ringing) return;
    if (self.relay_only and !hasRelay(servers)) {
        if (!self.is_outgoing) try self.signal(.reject);
        return self.end(now_ms, .connection_failed);
    }
    self.is_open = true;
    try self.effect(.{ .media = .{ .open_peer = .{ .session = self.session, .ice_servers = self.servers, .relay_only = self.relay_only, .camera = self.camera_on, .video = self.video or self.camera_on } } });
    if (self.muted) try self.effect(.{ .media = .{ .set_enabled = .{ .session = self.session, .kind = .microphone, .enabled = false } } });
    if (self.is_outgoing) return self.effect(.{ .media = .{ .create_offer = .{ .session = self.session } } });
    try self.effect(.{ .media = .{ .remote_description = .{ .session = self.session, .kind = .offer, .sdp = self.remote_offer } } });
    try self.useEarly();
    try self.effect(.{ .media = .{ .create_answer = .{ .session = self.session } } });
}

pub fn hasRelay(servers: []const MediaEngine.IceServer) bool {
    return for (servers) |server| {
        for (server.uris) |uri| if (std.ascii.startsWithIgnoreCase(uri, "turn:") or std.ascii.startsWithIgnoreCase(uri, "turns:")) return true;
    } else false;
}

/// False if it was too late, or nothing rings.
pub fn accept(self: *DirectCall, now_ms: u64, video: bool) Error!bool {
    self.begin();
    if (self.state != .incoming_ringing) return false;
    if (now_ms >= self.deadline.?) {
        try self.end(now_ms, .missed);
        return false;
    }
    try self.answer(now_ms, video);
    return true;
}

fn answer(self: *DirectCall, now_ms: u64, video: bool) Error!void {
    self.state = .connecting;
    // Without pictures in the offer there is nothing to send them in. The camera can come later, with a new offer.
    self.camera_on = video and self.video;
    self.deadline = now_ms + connect_ms;
    try self.effect(.{ .ring = .none });
    try self.effect(.fetch_turn);
}

/// Ends the call, or declines one that was not answered yet.
pub fn hangup(self: *DirectCall, now_ms: u64) Error!void {
    self.begin();
    if (!self.isLive()) return;
    if (!self.is_outgoing and !self.is_announced) {
        try self.signal(.reject);
        return self.end(now_ms, .rejected);
    }
    if (self.is_announced) try self.signal(.{ .hangup = .user_hangup });
    try self.end(now_ms, .local_hangup);
}

pub fn setMuted(self: *DirectCall, muted: bool) Error!void {
    self.begin();
    if (!self.isLive() or self.muted == muted) return;
    self.muted = muted;
    // A held call stays silent, and has the new state when it goes on.
    if (self.is_open) try self.effect(.{ .media = .{ .set_enabled = .{ .session = self.session, .kind = .microphone, .enabled = !muted } } });
    try self.tellStreams();
}

pub fn setCamera(self: *DirectCall, on: bool) Error!void {
    self.begin();
    if (!self.isLive() or self.camera_on == on) return;
    self.camera_on = on;
    if (self.is_open) try self.effect(.{ .media = .{ .set_enabled = .{ .session = self.session, .kind = .camera, .enabled = on } } });
    try self.tellStreams();
}

pub fn setHeld(self: *DirectCall, held: bool) Error!void {
    self.begin();
    if (!self.isConnected() or self.held == held) return;
    self.held = held;
    if (self.state != .reconnecting) self.state = if (held) .held else .active;
    try self.effect(.{ .media = .{ .set_hold = .{ .session = self.session, .held = held } } });
    try self.tellStreams();
}

pub fn setSharing(self: *DirectCall, on: bool) Error!void {
    self.begin();
    if (!self.isConnected() or self.sharing == on) return;
    self.sharing = on;
    try self.effect(.{ .media = if (on) .{ .start_share = .{ .session = self.session } } else .{ .stop_share = .{ .session = self.session } } });
    if (!on) self.screen_stream = "";
    try self.tellStreams();
}

/// An event could not be sent. Nothing more is, as it would not arrive either, or not encrypted.
pub fn signalFailed(self: *DirectCall, now_ms: u64, cause: enum { encryption, other }) Error!void {
    self.begin();
    if (!self.isLive()) return;
    try self.end(now_ms, if (cause == .encryption) .encryption_unavailable else .connection_failed);
}

/// The app has no media engine, or it refused a command.
pub fn mediaFailed(self: *DirectCall, now_ms: u64) Error!void {
    self.begin();
    if (!self.isLive()) return;
    try self.fail(now_ms, .user_media_failed, .media_failed);
}

fn fail(self: *DirectCall, now_ms: u64, told: calls.HangupReason, reason: EndReason) Error!void {
    if (self.is_announced) {
        try self.signal(.{ .hangup = told });
    } else if (!self.is_outgoing and self.state != .incoming_ringing) try self.signal(.reject);
    try self.end(now_ms, reason);
}

fn end(self: *DirectCall, now_ms: u64, reason: EndReason) Error!void {
    if (self.is_open) try self.effect(.{ .media = .{ .close = .{ .session = self.session } } });
    try self.effect(.{ .ring = .none });
    try self.effect(.{ .ended = reason });
    self.is_open = false;
    self.state = .ended;
    self.reason = reason;
    self.ended_ms = now_ms;
    self.sharing = false;
    self.deadline = null;
    self.flush_at = null;
    self.restart_at = null;
    self.offer_until = null;
    self.making_offer = false;
    self.wants_offer = false;
    // The rest is wiped with `dismiss` or the next call.
    self.early = .empty;
    self.local = .empty;
    self.servers = &.{};
    std.crypto.secureZero(u8, @constCast(self.remote_offer));
    self.remote_offer = "";
}

pub fn tick(self: *DirectCall, now_ms: u64) Error!void {
    self.begin();
    if (!self.isLive()) return;
    if (isDue(self.flush_at, now_ms)) try self.flush();
    if (isDue(self.restart_at, now_ms)) try self.restart();
    if (isDue(self.offer_until, now_ms)) {
        // The peer did not answer, and does not take the answer to an old offer.
        self.offer_until = null;
        try self.effect(.{ .media = .{ .remote_description = .{ .session = self.session, .kind = .rollback, .sdp = "" } } });
        try self.offerAgain();
    }
    if (!isDue(self.deadline, now_ms)) return;
    switch (self.state) {
        .idle, .ended, .active, .held => {},
        .preparing => try self.end(now_ms, .media_failed),
        .outgoing_ringing => try self.fail(now_ms, .invite_timeout, .invite_timeout),
        .incoming_ringing => try self.end(now_ms, .missed),
        .connecting => try self.fail(now_ms, .ice_timeout, .connection_failed),
        .reconnecting => try self.fail(now_ms, .ice_failed, .connection_failed),
    }
}

fn isDue(at: ?u64, now_ms: u64) bool {
    return now_ms >= at orelse return false;
}

fn flush(self: *DirectCall) Error!void {
    self.flush_at = null;
    if (self.local.items.len == 0) return;
    const list = try self.scratch.allocator().dupe(calls.Candidate, self.local.items);
    self.local.clearRetainingCapacity();
    try self.signal(.{ .candidates = list });
}

fn restart(self: *DirectCall) Error!void {
    self.restart_at = null;
    try self.effect(.{ .media = .{ .restart_ice = .{ .session = self.session, .ice_servers = self.servers } } });
}

/// What the peer has to know to show a muted microphone or a camera that is off. It ignores streams
/// that are left out, so there is no empty list.
fn streams(self: *DirectCall) Error!?[]const calls.Stream {
    const list = try self.scratch.allocator().alloc(calls.Stream, 2);
    var len: usize = 0;
    if (self.media_stream.len > 0) {
        list[len] = .{ .id = self.media_stream, .purpose = .@"m.usermedia", .audio_muted = self.muted or self.held, .video_muted = !self.camera_on or self.held };
        len += 1;
    }
    if (self.screen_stream.len > 0 and self.sharing and !std.mem.eql(u8, self.screen_stream, self.media_stream)) {
        list[len] = .{ .id = self.screen_stream, .purpose = .@"m.screenshare" };
        len += 1;
    }
    return if (len > 0) list[0..len] else null;
}

fn tellStreams(self: *DirectCall) Error!void {
    if (!self.is_announced) return;
    try self.signal(.{ .sdp_stream_metadata_changed = try self.streams() orelse return });
}

/// An event of the engine, which borrows only for this call.
pub fn media(self: *DirectCall, now_ms: u64, event: MediaEngine.Event) Error!void {
    self.begin();
    if (!self.isLive() or event.sessionOf() != self.session) return;
    switch (event) {
        .local_description => |local| try self.describe(now_ms, local.kind, local.sdp),
        .local_candidate => |local| {
            if (self.local.items.len >= max_early_candidates or local.candidate.len > max_candidate_bytes) return;
            try self.local.append(self.arena.allocator(), .{
                .candidate = try self.keep(local.candidate),
                .sdp_mid = if (local.sdp_mid) |mid| try self.keep(mid) else null,
                .sdp_m_line_index = local.sdp_m_line_index,
            });
            if (self.is_announced and self.flush_at == null) self.flush_at = now_ms + flush_ms;
        },
        .connection => |change| try self.connection(now_ms, change.state),
        .negotiation_needed => {
            self.wants_offer = true;
            try self.offerAgain();
        },
        .failed => |failed| switch (failed.reason) {
            .unavailable, .media => try self.fail(now_ms, .user_media_failed, .media_failed),
            .negotiation => try self.fail(now_ms, .unknown_error, .connection_failed),
            .transport => try self.fail(now_ms, .ice_failed, .connection_failed),
        },
        .closed => try self.fail(now_ms, .user_media_failed, .media_failed),
        .permission_denied => |denied| switch (denied.kind) {
            // Nobody wants to be in a call without knowing that they are not heard.
            .microphone => try self.fail(now_ms, .user_media_failed, .media_failed),
            .camera => {
                self.camera_on = false;
                try self.tellStreams();
            },
            .screen => {
                self.sharing = false;
                self.screen_stream = "";
                try self.tellStreams();
            },
        },
        .track_added => |track| if (track.is_local) {
            if (track.kind == .screen) {
                self.screen_stream = try self.keep(track.stream);
                try self.tellStreams();
            } else if (!std.mem.eql(u8, self.media_stream, track.stream)) self.media_stream = try self.keep(track.stream);
        },
        .devices, .device_lost, .track_removed, .frame_ready, .participant_joined, .participant_left, .active_speakers, .encryption_status => {},
    }
}

fn describe(self: *DirectCall, now_ms: u64, kind: MediaEngine.DescriptionKind, borrowed: Text) Error!void {
    const sdp = try self.scratch.allocator().dupe(u8, borrowed);
    const own: calls.Description = .{ .type = @tagName(kind), .sdp = sdp };
    switch (kind) {
        .rollback => {},
        .offer => if (self.state == .preparing) {
            self.is_announced = true;
            self.state = .outgoing_ringing;
            self.deadline = now_ms + invite_lifetime_ms;
            try self.signal(.{ .invite = .{ .offer = own, .lifetime_ms = invite_lifetime_ms, .invitee = self.peer, .streams = try self.streams() } });
            try self.effect(.{ .ring = .outgoing });
        } else if (self.discards_offer) {
            self.discards_offer = false;
        } else if (self.making_offer) {
            self.making_offer = false;
            self.offer_until = now_ms + negotiate_lifetime_ms;
            try self.signal(.{ .negotiate = .{ .description = own, .lifetime_ms = negotiate_lifetime_ms, .streams = try self.streams() } });
        },
        .answer => if (!self.is_outgoing and !self.is_answered) {
            self.is_answered = true;
            self.is_announced = true;
            try self.signal(.{ .answer = .{ .answer = own, .streams = try self.streams() } });
        } else {
            try self.signal(.{ .negotiate = .{ .description = own, .lifetime_ms = negotiate_lifetime_ms, .streams = try self.streams() } });
            try self.offerAgain();
        },
    }
    if (self.is_announced and self.local.items.len > 0 and self.flush_at == null) self.flush_at = now_ms + flush_ms;
}

/// Sends the offer that is wanted, unless one is on its way or the call is not that far.
fn offerAgain(self: *DirectCall) Error!void {
    if (!self.wants_offer or self.making_offer or self.offer_until != null or !self.has_remote or !self.is_announced) return;
    self.wants_offer = false;
    self.making_offer = true;
    try self.effect(.{ .media = .{ .create_offer = .{ .session = self.session } } });
}

fn connection(self: *DirectCall, now_ms: u64, state: MediaEngine.ConnectionState) Error!void {
    switch (state) {
        .connecting => {},
        .connected => {
            if (!self.isConnected() and self.state != .connecting) return;
            self.state = if (self.held) .held else .active;
            self.deadline = null;
            self.restart_at = null;
            if (self.started_ms == null) self.started_ms = now_ms;
            try self.offerAgain();
        },
        .disconnected, .failed => {
            if (!self.isConnected()) {
                if (state == .failed) try self.fail(now_ms, .ice_failed, .connection_failed);
                return;
            }
            if (self.state != .reconnecting) self.deadline = now_ms + reconnect_ms;
            self.state = .reconnecting;
            if (state == .failed) try self.restart() else self.restart_at = now_ms + restart_ms;
        },
    }
}

/// An event of any room. Ignores what is not about this call, and an invite while another call is on.
pub fn receive(self: *DirectCall, now_ms: u64, event: Received) Error!void {
    self.begin();
    const call = event.call;
    if (call.body == .invite) return self.invited(now_ms, event);
    if (!self.isLive() or !std.mem.eql(u8, call.call_id, self.call_id) or !std.mem.eql(u8, event.room_id, self.room_id)) return;
    if (std.mem.eql(u8, event.sender, self.own_user)) {
        // Another device of the user took care of it. The own echo has the own party.
        if (self.state != .incoming_ringing or std.mem.eql(u8, call.party_id orelse "", self.party_id)) return;
        switch (call.body) {
            .answer => try self.end(now_ms, .answered_elsewhere),
            .reject => try self.end(now_ms, .rejected),
            else => {},
        }
        return;
    }
    if (!matchesParty(call, event.sender, self.peer, self.remote_party)) return;
    const party = call.party_id orelse "";
    switch (call.body) {
        .invite => unreachable,
        .candidates => |list| {
            var it = list.iterator();
            while (it.next()) |candidate| try self.remoteCandidate(party, candidate);
        },
        .answer => |reply| {
            if (self.state != .outgoing_ringing or !std.mem.eql(u8, reply.answer.type, "answer")) return;
            if (reply.streams) |metadata| try self.note(metadata);
            try self.select(party);
            self.state = .connecting;
            self.deadline = now_ms + connect_ms;
            try self.effect(.{ .ring = .none });
            try self.effect(.{ .media = .{ .remote_description = .{ .session = self.session, .kind = .answer, .sdp = try self.scratch.allocator().dupe(u8, reply.answer.sdp) } } });
            try self.useEarly();
            try self.offerAgain();
        },
        // The caller does not decide twice, so this is also about a rejection.
        .select_answer => |selected| {
            if (self.is_outgoing or std.mem.eql(u8, selected, self.party_id)) return;
            try self.end(now_ms, .answered_elsewhere);
        },
        .reject => {
            if (self.state != .outgoing_ringing) return;
            // The other devices of the callee stop too.
            try self.select(party);
            try self.end(now_ms, .rejected);
        },
        .hangup => |why| {
            // One of several devices that has not answered decides nothing. Version 0 rejects like this.
            if (self.state == .outgoing_ringing) return if (call.version == .v0) self.end(now_ms, .rejected);
            if (self.state == .incoming_ringing) return self.end(now_ms, .missed);
            try self.end(now_ms, switch (why) {
                .ice_failed, .ice_timeout => .connection_failed,
                .user_media_failed => .media_failed,
                else => .remote_hangup,
            });
        },
        .negotiate => |negotiate| {
            if (calls.isExpired(negotiate.lifetime_ms, event.age_ms, 0)) return;
            if (negotiate.streams) |metadata| try self.note(metadata);
            try self.negotiated(negotiate.description);
        },
        .sdp_stream_metadata_changed => |metadata| try self.note(metadata),
    }
}

fn invited(self: *DirectCall, now_ms: u64, event: Received) Error!void {
    const invite = event.call.body.invite;
    if (std.mem.eql(u8, event.sender, event.own_user) or !isForUser(event.call, event.own_user)) return;
    if (calls.isExpired(invite.lifetime_ms, event.age_ms, 0) or !std.mem.eql(u8, invite.offer.type, "offer")) return;
    var accepts: ?bool = null;
    if (self.isLive()) {
        const is_glare = self.is_outgoing and (self.state == .preparing or self.state == .outgoing_ringing) and
            std.mem.eql(u8, self.room_id, event.room_id) and std.mem.eql(u8, self.peer, event.sender);
        // The other device keeps ringing, as may other devices of the user.
        if (!is_glare) return;
        if (resolveGlare(if (self.is_announced) self.call_id else null, event.call.call_id) == .keep_outgoing) return;
        // Both users want to talk, so nobody is asked again.
        accepts = self.camera_on;
        if (self.is_announced) try self.signal(.{ .hangup = .user_hangup });
        try self.end(now_ms, .glare);
    }
    const muted = accepts != null and self.muted;
    self.reset();
    try self.identify(event.room_id, event.own_user, event.sender, event.call.call_id);
    self.muted = muted;
    self.relay_only = event.relay_only;
    self.remote_party = if (event.call.party_id) |party| try self.keep(party) else null;
    self.remote_offer = try self.keep(invite.offer.sdp);
    self.video = offersVideo(invite.offer.sdp);
    if (invite.streams) |metadata| try self.note(metadata);
    if (accepts) |video| return self.answer(now_ms, video);
    self.state = .incoming_ringing;
    const age: u64 = @intCast(@max(event.age_ms, 0));
    self.deadline = now_ms + @min(invite.lifetime_ms - age, max_ring_ms);
    try self.effect(.{ .ring = .incoming });
}

/// Not a parser: only tells what kind of call to announce.
pub fn offersVideo(sdp: Text) bool {
    return std.mem.find(u8, sdp, "m=video") != null;
}

/// The first stream for each purpose counts.
fn note(self: *DirectCall, metadata: calls.StreamMetadata) Error!void {
    var it = metadata.iterator();
    var has_media = false;
    self.remote_screen_off = true;
    while (it.next()) |stream| switch (stream.purpose) {
        .@"m.usermedia" => if (!has_media) {
            has_media = true;
            self.remote_muted = stream.audio_muted;
            self.remote_camera_off = stream.video_muted;
            try self.rename(&self.remote_media_stream, stream.id);
        },
        .@"m.screenshare" => if (self.remote_screen_off) {
            self.remote_screen_off = false;
            try self.rename(&self.remote_screen_stream, stream.id);
        },
    };
}

fn rename(self: *DirectCall, name: *Text, next: Text) Error!void {
    if (!std.mem.eql(u8, name.*, next)) name.* = try self.keep(next);
}

/// What a video of the peer shows. Only its messages say that for sure, and the engine guesses.
pub fn kindOf(self: *const DirectCall, stream: Text, guess: MediaEngine.TrackKind) MediaEngine.TrackKind {
    if (stream.len == 0 or guess == .microphone) return guess;
    if (std.mem.eql(u8, stream, self.remote_screen_stream)) return .screen;
    return if (std.mem.eql(u8, stream, self.remote_media_stream)) .camera else guess;
}

fn select(self: *DirectCall, party: Text) Error!void {
    self.remote_party = try self.keep(party);
    // Version 0 has no party.
    if (party.len > 0) try self.signal(.{ .select_answer = self.remote_party.? });
}

fn remoteCandidate(self: *DirectCall, party: Text, candidate: calls.Candidate) Error!void {
    if (candidate.candidate.len > max_candidate_bytes) return;
    if (self.has_remote) return self.effect(.{ .media = .{ .remote_candidate = try self.toMedia(candidate) } });
    if (self.early.items.len >= max_early_candidates) return;
    try self.early.append(self.arena.allocator(), .{ .party = try self.keep(party), .candidate = try clone(self.arena.allocator(), candidate) });
}

fn toMedia(self: *DirectCall, candidate: calls.Candidate) Error!MediaEngine.Candidate {
    const copy = try clone(self.scratch.allocator(), candidate);
    return .{ .session = self.session, .candidate = copy.candidate, .sdp_mid = copy.sdp_mid, .sdp_m_line_index = copy.sdp_m_line_index };
}

/// The remote description is set, so the candidates that came before it can follow.
fn useEarly(self: *DirectCall) Error!void {
    self.has_remote = true;
    for (self.early.items) |early| {
        if (!std.mem.eql(u8, early.party, self.remote_party orelse early.party)) continue;
        try self.effect(.{ .media = .{ .remote_candidate = try self.toMedia(early.candidate) } });
    }
    self.early = .empty;
}

/// Perfect negotiation: if both sides offer, the callee gives in.
fn negotiated(self: *DirectCall, description: calls.Description) Error!void {
    if (!self.has_remote or !self.is_announced) return;
    const sdp = try self.scratch.allocator().dupe(u8, description.sdp);
    if (std.mem.eql(u8, description.type, "answer")) {
        if (self.offer_until == null) return;
        self.offer_until = null;
        try self.effect(.{ .media = .{ .remote_description = .{ .session = self.session, .kind = .answer, .sdp = sdp } } });
        return self.offerAgain();
    }
    if (!std.mem.eql(u8, description.type, "offer")) return;
    if (self.making_offer or self.offer_until != null) {
        if (self.is_outgoing) return;
        self.discards_offer = self.making_offer;
        self.making_offer = false;
        self.offer_until = null;
        self.wants_offer = true;
        try self.effect(.{ .media = .{ .remote_description = .{ .session = self.session, .kind = .rollback, .sdp = "" } } });
    }
    try self.effect(.{ .media = .{ .remote_description = .{ .session = self.session, .kind = .offer, .sdp = sdp } } });
    try self.effect(.{ .media = .{ .create_answer = .{ .session = self.session } } });
}
