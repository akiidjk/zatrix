//! The call of a room: a `PeerAdapter.Session` whose other side is a LiveKit server. The server has two
//! connections with each client. Zatrix makes the offers of the one for what it sends, which is
//! `Session.webrtc`, so that devices and the shared screen are those of direct calls. The server makes the
//! offers of the one for what it receives, `subscriber`.
//!
//! Nothing is received that the app did not ask for, as only the app knows who is in the call of the room.
//!
//! A task reads what the server says, and does all of it under `PeerAdapter.control`. The threads of
//! GStreamer never take that. They take `mutex`, under which nobody waits for them.
//!
//! The token, addresses and names of people pass through here and are never written to a log.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("rtc_adapter");
const GStreamer = @import("GStreamer.zig");
const LiveKit = @import("LiveKit.zig");
const PeerAdapter = @import("PeerAdapter.zig");
const Sdp = @import("Sdp.zig");
const WebSocket = @import("WebSocket.zig");
const Wiping = @import("Wiping.zig");
const SfuCall = @This();
const Io = std.Io;
const Text = []const u8;
const Object = GStreamer.Object;
const Session = PeerAdapter.Session;
/// The token, addresses and names pass through it.
var wiping: Wiping = .{ .child = std.heap.c_allocator };
const gpa = wiping.allocator();
const adapter = &PeerAdapter.self;

/// Tracks without pictures, and pictures that nobody looks at, have no mailbox.
const no_slot = 0xff;
/// No track of the session itself has a number like these.
const first_track = 1 << 40;
const max_participants = 512;
const max_identity = 1024;
/// So long the app has to ask for a voice that is back, before the server stops sending it.
const unasked_ms = 2_000;
/// Pictures of the track before are still on their way through the player when a line gets another one.
/// ponytail: a time well above the 100 ms that WebRTC keeps them. Mark them by SSRC if a slow computer needs more.
const settle_ms = 500;
/// The server is gone if it takes this long to take in what was sent.
const send_timeout_ms: c_int = 15_000;

const Kind = enum { microphone, camera, screen };
const kinds = [_]Kind{ .microphone, .camera, .screen };

/// The ID that the server gave to a track.
const Sid = struct {
    buffer: [64]u8 = undefined,
    len: u8 = 0,

    fn init(text: Text) Sid {
        var sid: Sid = .{};
        // One that is too long names no track.
        if (text.len > sid.buffer.len) return sid;
        @memcpy(sid.buffer[0..text.len], text);
        sid.len = @intCast(text.len);
        return sid;
    }

    fn get(sid: *const Sid) Text {
        return sid.buffer[0..sid.len];
    }

    fn is(sid: *const Sid, text: Text) bool {
        return sid.len > 0 and std.mem.eql(u8, sid.get(), text);
    }
};

/// What a participant sends of one kind.
const Seat = struct {
    sid: Sid = .{},
    /// It is published and not muted, so the app knows it.
    is_live: bool = false,
    /// By the app.
    is_wanted: bool = false,
    /// The server was asked to send it. A microphone stays so while it is muted, or its first word would be lost.
    is_sent: bool = false,
    quality: ?LiveKit.Quality = null,
    /// What the app knows it as.
    id: u64 = 0,
    slot: u8 = no_slot,
    announced_ms: u64 = 0,
};

const Participant = struct {
    identity: []u8,
    sid: Sid,
    /// The one before. News of it can still come after the first of `sid`.
    old_sid: Sid = .{},
    seats: std.EnumArray(Kind, Seat) = .initFill(.{}),
    /// Of their voice, from 0 to 100.
    level: u8 = 0,
};

/// What is sent of one kind.
const Own = struct {
    /// What the description calls it.
    cid: Sid = .{},
    sid: Sid = .{},
    is_muted: bool = true,
};

/// One part of the description of `subscriber`. The server uses it for another track once the first is gone.
const Line = struct {
    call: *SfuCall,
    sid: Sid = .{},
    /// When it got the track after another one.
    changed_ms: ?u64 = null,
    /// The app does not want the track. Then nothing of it is played or shown.
    track: u64 = no_slot,
    /// Plays or shows it. The pipeline owns it.
    player: ?*Object = null,
};

const Link = enum(u8) { new, connected, interrupted, failed };

session: *Session,
threaded: Io.Threaded,
client: std.http.Client,
url: []u8,
token: []u8,
task: Io.Future(void) = undefined,
/// Set before the first message.
socket: ?WebSocket = null,
is_over: std.atomic.Value(bool) = .init(false),
own_sid: Sid = .{},
own: std.EnumArray(Kind, Own) = .initFill(.{}),
is_offering: bool = false,
/// Something changed since the last offer, or before there could be one.
wants_offer: bool = false,
participants: std.ArrayList(Participant) = .empty,
last_track: u64 = 0,
last_slot: u8 = 0,
ping_interval_ms: u64 = 10_000,
ping_timeout_ms: u64 = 30_000,
last_ping_ms: u64 = 0,
last_pong_ms: u64 = 0,
subscriber: *Object,
subscriber_mids: [Sdp.max_sections]PeerAdapter.Name = @splat(.{}),
/// For `lines` and the links. Also keeps two lines from filling one mailbox.
mutex: Io.Mutex = .init,
lines: [Sdp.max_sections]Line,
publishing: Link = .new,
receiving: Link = .new,
told: Link = .new,

/// Begins to connect. `session` has its connection for sending already.
pub fn create(session: *Session, url: Text, token: Text) !*SfuCall {
    const gst = &adapter.gst.?;
    const call = try gpa.create(SfuCall);
    errdefer gpa.destroy(call);
    const subscriber = gst.core.gst_element_factory_make("webrtcbin", null) orelse return error.Unavailable;
    PeerAdapter.prepare(subscriber);
    gst.setNumber(subscriber, "reuse-source-pads", 1);
    // From here on the pipeline has it.
    _ = gst.core.gst_bin_add(session.pipeline, subscriber);
    // It must not call back after `call` is gone.
    errdefer {
        _ = gst.core.gst_element_set_state(subscriber, GStreamer.state.none);
        _ = gst.core.gst_bin_remove(session.pipeline, subscriber);
    }
    call.* = .{
        .session = session,
        .threaded = .init(gpa, .{}),
        .client = undefined,
        .url = undefined,
        .token = undefined,
        .subscriber = subscriber,
        .lines = @splat(.{ .call = call }),
    };
    errdefer call.threaded.deinit();
    const io = call.threaded.io();
    call.client = .{ .allocator = gpa, .io = io };
    call.url = try gpa.dupe(u8, url);
    errdefer gpa.free(call.url);
    call.token = try gpa.dupe(u8, token);
    errdefer call.forgetToken();
    for ([_]struct { [*:0]const u8, GStreamer.Callback }{
        .{ "on-ice-candidate", &candidateFound },
        .{ "notify::connection-state", &connectionChanged },
        .{ "pad-added", &padAdded },
        .{ "on-new-transceiver", &transceiverAdded },
    }) |signal| _ = gst.core.g_signal_connect_data(subscriber, signal[0], signal[1], call, null, 0);
    if (gst.core.gst_element_sync_state_with_parent(subscriber) == 0) return error.Unavailable;
    call.task = try io.concurrent(run, .{call});
    return call;
}

/// Nothing is played or read from now on.
pub fn end(call: *SfuCall) void {
    call.is_over.store(true, .release);
    for (call.participants.items) |*participant| for (&participant.seats.values) |*seat| {
        seat.is_wanted = false;
    };
    call.bind();
}

/// Says goodbye, so that the others know at once.
pub fn leave(call: *SfuCall) void {
    call.end();
    if (call.socket) |*socket| {
        call.send(.leave);
        socket.writeClose() catch {};
    }
}

/// After `leave` and the end of the pipeline.
pub fn destroy(call: *SfuCall) void {
    const io = call.threaded.io();
    // It may wait for `control`, which the caller has.
    call.task.cancel(io);
    if (call.socket) |*socket| socket.deinit();
    call.client.deinit();
    call.forgetToken();
    gpa.free(call.url);
    for (call.participants.items) |participant| gpa.free(participant.identity);
    call.participants.deinit(gpa);
    call.threaded.deinit();
    gpa.destroy(call);
}

fn forgetToken(call: *SfuCall) void {
    gpa.free(call.token);
    call.token = &.{};
}

// The connection to the server

fn run(call: *SfuCall) void {
    call.listen() catch {};
    // Whoever sets this has `control`, so it must not be waited for.
    if (call.is_over.load(.acquire)) return;
    adapter.control.lock(call.threaded.io()) catch return;
    defer adapter.control.unlock(call.threaded.io());
    // The app asks for a new token and comes again.
    if (!call.is_over.load(.acquire)) PeerAdapter.fail(call.session, c.ZRTC_FAILURE_TRANSPORT);
}

fn listen(call: *SfuCall) !void {
    const io = call.threaded.io();
    const url = try std.fmt.allocPrint(gpa, "{s}/rtc?auto_subscribe=0&protocol={d}", .{ std.mem.trimEnd(u8, call.url, "/"), LiveKit.protocol_version });
    defer gpa.free(url);
    {
        var socket: WebSocket = try .connect(&call.client, url, call.token);
        errdefer socket.deinit();
        if (builtin.os.tag == .linux) std.posix.setsockopt(socket.connection.stream_reader.stream.socket.handle, std.posix.IPPROTO.TCP, std.os.linux.TCP.USER_TIMEOUT, std.mem.asBytes(&send_timeout_ms)) catch {};
        try adapter.control.lock(io);
        defer adapter.control.unlock(io);
        if (call.is_over.load(.acquire)) return error.Canceled;
        call.forgetToken();
        call.socket = socket;
    }
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(gpa);
    while (true) {
        try call.socket.?.read(gpa, &message);
        const response: LiveKit.Response = try .parse(message.items);
        try adapter.control.lock(io);
        defer adapter.control.unlock(io);
        if (call.is_over.load(.acquire)) return;
        try call.handle(response);
    }
}

fn now(call: *SfuCall) u64 {
    return @intCast(Io.Clock.awake.now(call.threaded.io()).toMilliseconds());
}

/// From any thread. If it fails, the task that reads finds out too.
fn send(call: *SfuCall, request: LiveKit.Request) void {
    const socket = if (call.socket) |*socket| socket else return;
    const bytes = request.encodeAlloc(gpa) catch return;
    defer gpa.free(bytes);
    socket.write(bytes) catch {};
}

fn handle(call: *SfuCall, response: LiveKit.Response) !void {
    if (call.own_sid.len == 0 and response != .join) return;
    switch (response) {
        .join => |join| try call.joined(join),
        .offer => |sdp| try call.receive(sdp),
        .answer => |sdp| {
            if (!call.is_offering) return;
            call.is_offering = false;
            try PeerAdapter.accept(call.session, false, sdp);
            if (call.wants_offer) call.negotiate();
        },
        .trickle => |trickle| try call.addCandidate(trickle),
        .update => |update| {
            try call.readParticipants(update, 1);
            call.bind();
        },
        .published => |published| for (kinds) |kind| {
            const own = call.own.getPtr(kind);
            if (own.cid.is(published.cid)) own.sid = .init(published.sid);
        },
        .leave => return error.Closed,
        .speakers => |speakers| try call.speakersChanged(speakers),
        .pong => call.last_pong_ms = call.now(),
        .other => {},
    }
    call.tellMutes();
}

fn joined(call: *SfuCall, join: Text) !void {
    if (call.own_sid.len > 0) return error.InvalidMessage;
    var reader = LiveKit.read(join);
    while (try reader.next()) |field| switch (field.number) {
        2 => call.own_sid = .init((try LiveKit.Participant.parse(field.text())).sid),
        5 => try call.addServer(field.text()),
        // In seconds. A strange server must not make this busy, or wait for days.
        10 => if (field.has()) {
            call.ping_timeout_ms = 1000 * std.math.clamp(field.int(), 5, 120);
        },
        11 => if (field.has()) {
            call.ping_interval_ms = 1000 * std.math.clamp(field.int(), 1, 60);
        },
        else => {},
    };
    if (call.own_sid.len == 0) return error.InvalidMessage;
    call.last_pong_ms = call.now();
    call.last_ping_ms = call.last_pong_ms;
    try call.readParticipants(join, 3);
    if (call.wants_offer) call.negotiate();
}

fn addServer(call: *SfuCall, bytes: Text) !void {
    var uris: [8]c.zrtc_text = undefined;
    var server: c.zrtc_ice_server = .{ .uris = &uris, .uri_count = 0, .username = PeerAdapter.toC(""), .credential = PeerAdapter.toC("") };
    var reader = LiveKit.read(bytes);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (server.uri_count < uris.len) {
            uris[server.uri_count] = PeerAdapter.toC(field.text());
            server.uri_count += 1;
        },
        2 => server.username = PeerAdapter.toC(field.text()),
        3 => server.credential = PeerAdapter.toC(field.text()),
        else => {},
    };
    for ([_]*Object{ call.session.webrtc.?, call.subscriber }) |webrtc| PeerAdapter.addServer(webrtc, server);
}

/// The watcher comes here all the time, also after what the devices did by themselves.
pub fn tick(call: *SfuCall) void {
    if (call.own_sid.len == 0) return;
    call.tellMutes();
    const time = call.now();
    if (time - call.last_pong_ms > call.ping_timeout_ms) return PeerAdapter.fail(call.session, c.ZRTC_FAILURE_TRANSPORT);
    for (call.participants.items) |*participant| {
        const seat = participant.seats.getPtr(.microphone);
        if (seat.is_live and !seat.is_wanted and time - seat.announced_ms > unasked_ms) call.subscribe(seat, false);
    }
    if (time - call.last_ping_ms < call.ping_interval_ms) return;
    call.last_ping_ms = time;
    call.send(.{ .ping = time });
}

// What is sent

/// Offers what `Session` sends now, once the server is there and has answered the last offer.
pub fn negotiate(call: *SfuCall) void {
    call.wants_offer = call.own_sid.len == 0 or call.is_offering;
    if (call.wants_offer) return;
    call.is_offering = true;
    PeerAdapter.offer(call.session) catch PeerAdapter.fail(call.session, c.ZRTC_FAILURE_NEGOTIATION);
}

/// `offer` made this. The server wants to know what a track is before it comes.
pub fn tellOffer(call: *SfuCall, sdp: Text) void {
    const parsed = Sdp.parse(sdp);
    for (parsed.sections()) |section| {
        const kind: Kind = switch (section.kind) {
            .audio => .microphone,
            .video => if (std.mem.eql(u8, section.stream, PeerAdapter.screen_stream_name)) .screen else .camera,
            .other => continue,
        };
        const own = call.own.getPtr(kind);
        if (own.cid.len > 0 or section.track.len == 0) continue;
        own.* = .{ .cid = .init(section.track), .is_muted = call.isMuted(kind) };
        call.send(.{ .add_track = .{
            .cid = own.cid.get(),
            .source = switch (kind) {
                .microphone => .microphone,
                .camera => .camera,
                .screen => .screen,
            },
            .is_muted = own.is_muted,
            .width = switch (kind) {
                .microphone => 0,
                .camera => 1280,
                .screen => 1920,
            },
            .height = switch (kind) {
                .microphone => 0,
                .camera => 720,
                .screen => 1080,
            },
        } });
    }
    call.send(.{ .offer = sdp });
}

fn isMuted(call: *const SfuCall, kind: Kind) bool {
    return switch (kind) {
        inline else => |tag| @field(call.session, @tagName(tag)).source,
    } == null;
}

/// A track that ended is muted, which looks the same to the others and needs no new offer.
pub fn tellMutes(call: *SfuCall) void {
    for (kinds) |kind| {
        const own = call.own.getPtr(kind);
        const is_muted = call.isMuted(kind);
        if (own.sid.len == 0 or own.is_muted == is_muted) continue;
        own.is_muted = is_muted;
        call.send(.{ .mute = .{ .sid = own.sid.get(), .is_muted = is_muted } });
    }
}

// Who is there

fn readParticipants(call: *SfuCall, bytes: Text, number: u32) !void {
    var reader = LiveKit.read(bytes);
    while (try reader.next()) |field| if (field.number == number) try call.readParticipant(try .parse(field.text()));
}

fn find(call: *SfuCall, identity: Text) ?usize {
    for (call.participants.items, 0..) |participant, index| if (std.mem.eql(u8, participant.identity, identity)) return index;
    return null;
}

fn readParticipant(call: *SfuCall, news: LiveKit.Participant) !void {
    const host = adapter.host;
    const id = call.session.id;
    if (news.identity.len == 0 or call.own_sid.is(news.sid)) return;
    // The app would never hear of such a name.
    if (news.identity.len > max_identity or !std.unicode.utf8ValidateSlice(news.identity)) return;
    if (news.is_gone) {
        const index = call.find(news.identity) orelse return;
        // One that came back is there under a new ID before the old one goes.
        if (!call.participants.items[index].sid.is(news.sid)) return;
        const participant = call.participants.orderedRemove(index);
        defer gpa.free(participant.identity);
        return host.participant_left.?(host.ctx, id, PeerAdapter.toC(participant.identity));
    }
    const index = call.find(news.identity) orelse index: {
        if (call.participants.items.len >= max_participants) return;
        try call.participants.ensureUnusedCapacity(gpa, 1);
        call.participants.appendAssumeCapacity(.{ .identity = try gpa.dupe(u8, news.identity), .sid = .init(news.sid) });
        host.participant_joined.?(host.ctx, id, PeerAdapter.toC(news.identity));
        break :index call.participants.items.len - 1;
    };
    const participant = &call.participants.items[index];
    if (participant.old_sid.is(news.sid)) return;
    if (!participant.sid.is(news.sid)) {
        participant.old_sid = participant.sid;
        participant.sid = .init(news.sid);
        participant.level = 0;
    }
    for (kinds) |kind| call.readTrack(participant, kind, news.track(switch (kind) {
        .microphone => .microphone,
        .camera => .camera,
        // ponytail: the sound of a shared screen is left out. It needs a kind of its own up to the app.
        .screen => .screen,
    }));
}

fn readTrack(call: *SfuCall, participant: *Participant, kind: Kind, track: ?LiveKit.Track) void {
    const host = adapter.host;
    const seat = participant.seats.getPtr(kind);
    const sid: Sid = if (track) |found| .init(found.sid) else .{};
    const is_new = !std.mem.eql(u8, seat.sid.get(), sid.get());
    if (is_new) {
        call.subscribe(seat, false);
        seat.sid = sid;
        seat.quality = null;
    }
    const is_live = sid.len > 0 and !track.?.is_muted;
    if (seat.is_live and !is_live) {
        // The app asks for it again when it is back.
        const id = seat.id;
        seat.is_live = false;
        seat.is_wanted = false;
        seat.slot = no_slot;
        if (kind != .microphone) call.subscribe(seat, false);
        host.track_removed.?(host.ctx, call.session.id, id);
    } else if (is_live and !seat.is_live) {
        seat.is_live = true;
        call.announce(participant, kind);
    } else if (is_new and seat.is_wanted) call.subscribe(seat, true);
}

/// Tells the app what to know a track as from now on. Its low byte is the mailbox.
fn announce(call: *SfuCall, participant: *Participant, kind: Kind) void {
    const seat = participant.seats.getPtr(kind);
    call.last_track += 1;
    seat.announced_ms = call.now();
    seat.id = first_track | call.last_track << 8 | seat.slot;
    const host = adapter.host;
    host.track_added.?(host.ctx, call.session.id, seat.id, @backingInt(kind), PeerAdapter.toC(participant.identity), false, PeerAdapter.toC(""));
}

fn subscribe(call: *SfuCall, seat: *Seat, wanted: bool) void {
    if (seat.is_sent == wanted or seat.sid.len == 0) return;
    seat.is_sent = wanted;
    seat.quality = null;
    call.send(.{ .subscribe = .{ .sid = seat.sid.get(), .wanted = wanted } });
}

pub fn setSubscription(call: *SfuCall, identity: Text, kind_number: c.zrtc_track_kind, wanted: bool) void {
    const participant = &call.participants.items[call.find(identity) orelse return];
    const kind: Kind = std.enums.fromInt(Kind, kind_number) orelse return;
    const seat = participant.seats.getPtr(kind);
    if (!seat.is_live or seat.is_wanted == wanted) return;
    seat.is_wanted = wanted;
    if (kind != .microphone) {
        seat.slot = if (wanted) call.freeSlot() else no_slot;
        // Before the first picture, and before another track gets the mailbox.
        call.announce(participant, kind);
    }
    call.subscribe(seat, wanted);
    call.bind();
}

/// The one that was given back the longest ago, as the app may still look for the old picture. Without one
/// left, a track has no pictures, and the app shows an avatar.
fn freeSlot(call: *SfuCall) u8 {
    for (1..c.ZRTC_TRACK_SLOTS + 1) |step| {
        const slot: u8 = @intCast((call.last_slot + step) % c.ZRTC_TRACK_SLOTS);
        if (slot == PeerAdapter.local_slot or slot == PeerAdapter.local_screen_slot) continue;
        for (call.participants.items) |*participant| {
            for (&participant.seats.values) |*seat| {
                if (seat.slot == slot) break;
            } else continue;
            break;
        } else {
            call.last_slot = slot;
            return slot;
        }
    }
    return no_slot;
}

/// Leads each line to where the app wants the track that it has now, and sound that nobody wants to nowhere.
fn bind(call: *SfuCall) void {
    const io = adapter.io;
    var cameras: usize = 0;
    for (call.participants.items) |*participant| cameras += @intFromBool(participant.seats.get(.camera).is_wanted);
    // Small pictures of many people cost as much as a large one of a few. Without smaller ones the server sends what there is.
    const quality: LiveKit.Quality = if (cameras <= 2) .high else if (cameras <= 6) .medium else .low;
    for (call.participants.items) |*participant| {
        const seat = participant.seats.getPtr(.camera);
        if (!seat.is_wanted or seat.quality == quality) continue;
        seat.quality = quality;
        call.send(.{ .quality = .{ .sid = seat.sid.get(), .quality = quality } });
    }
    call.mutex.lockUncancelable(io);
    defer call.mutex.unlock(io);
    for (&call.lines) |*line| {
        line.track = call.wantedTrack(line.sid.get());
        if (line.player) |player| PeerAdapter.setMute(player, line.track == no_slot);
    }
}

fn wantedTrack(call: *const SfuCall, sid: Text) u64 {
    for (call.participants.items) |*participant| for (&participant.seats.values) |*seat| {
        if (seat.is_wanted and seat.sid.is(sid)) return seat.id;
    };
    return no_slot;
}

/// The server only names those whose level changed.
fn speakersChanged(call: *SfuCall, bytes: Text) !void {
    var speakers: [32]c.zrtc_speaker = undefined;
    var len: usize = 0;
    var reader = LiveKit.read(bytes);
    while (try reader.next()) |field| {
        if (field.number != 1) continue;
        const speaker: LiveKit.Speaker = try .parse(field.text());
        for (call.participants.items) |*participant| if (participant.sid.is(speaker.sid)) {
            participant.level = speaker.level;
        };
    }
    for (call.participants.items) |participant| {
        if (participant.level == 0 or len == speakers.len) continue;
        speakers[len] = .{ .participant = PeerAdapter.toC(participant.identity), .level = participant.level };
        len += 1;
    }
    adapter.host.active_speakers.?(adapter.host.ctx, call.session.id, &speakers, len);
}

// What is received

fn receive(call: *SfuCall, sdp: Text) !void {
    const gst = &adapter.gst.?;
    const webrtc = &gst.call.?.webrtc;
    const text = try gpa.dupeSentinel(u8, sdp, 0);
    defer gpa.free(text);
    const offer = gst.describe(true, text.ptr) orelse return error.Failed;
    defer webrtc.gst_webrtc_session_description_free(offer);
    const parsed = Sdp.parse(text);
    PeerAdapter.keepNames(&call.subscriber_mids, parsed);
    {
        call.mutex.lockUncancelable(adapter.io);
        defer call.mutex.unlock(adapter.io);
        for (parsed.sections(), call.lines[0..parsed.len]) |section, *line| {
            if (line.sid.is(section.track)) continue;
            if (line.sid.len > 0) line.changed_ms = call.now();
            line.sid = .init(section.track);
        }
    }
    call.bind();
    if (!gst.set(call.subscriber, false, offer)) return error.Failed;
    const answer = gst.create(call.subscriber, false) orelse return error.Failed;
    defer webrtc.gst_webrtc_session_description_free(answer);
    const raw = gst.call.?.sdp.gst_sdp_message_as_text(answer.sdp) orelse return error.Failed;
    defer {
        std.crypto.secureZero(u8, std.mem.span(raw));
        gst.core.g_free(raw);
    }
    call.send(.{ .answer = std.mem.span(raw) });
    if (!gst.set(call.subscriber, true, answer)) return error.Failed;
}

const Candidate = struct { candidate: Text, sdpMid: ?Text = null, sdpMLineIndex: ?u32 = null };

fn addCandidate(call: *SfuCall, trickle: LiveKit.Response.Trickle) !void {
    if (trickle.candidate.len > 4096) return;
    const parsed = std.json.parseFromSlice(Candidate, gpa, trickle.candidate, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const names = if (trickle.is_publisher) &call.session.remote_mids else &call.subscriber_mids;
    PeerAdapter.addCandidate(if (trickle.is_publisher) call.session.webrtc.? else call.subscriber, names, parsed.value.candidate, parsed.value.sdpMid orelse "", parsed.value.sdpMLineIndex);
}

// What GStreamer says, on its own threads

/// Of both connections.
pub fn tellCandidate(call: *SfuCall, webrtc: *Object, index: c_uint, candidate: Text) void {
    const is_publisher = webrtc != call.subscriber;
    const names = if (is_publisher) &call.session.mids else &call.subscriber_mids;
    const json = std.json.Stringify.valueAlloc(gpa, Candidate{
        .candidate = candidate,
        .sdpMid = if (index < names.len) names[index].get() else "",
        .sdpMLineIndex = index,
    }, .{}) catch return;
    defer gpa.free(json);
    call.send(.{ .trickle = .{ .is_publisher = is_publisher, .candidate = json } });
}

fn candidateFound(webrtc: *Object, index: c_uint, candidate: [*:0]const u8, call: *SfuCall) callconv(.c) void {
    const text = std.mem.span(candidate);
    if (text.len > 0) call.tellCandidate(webrtc, index, text);
}

fn connectionChanged(webrtc: *Object, _: ?*anyopaque, call: *SfuCall) callconv(.c) void {
    call.tellConnection(webrtc);
}

/// The call has a connection once the server can send. The other one is only made for something to send.
pub fn tellConnection(call: *SfuCall, webrtc: *Object) void {
    var state: c_int = 0;
    adapter.gst.?.core.g_object_get(webrtc, "connection-state", &state, @as(?*anyopaque, null));
    call.mutex.lockUncancelable(adapter.io);
    defer call.mutex.unlock(adapter.io);
    (if (webrtc == call.subscriber) &call.receiving else &call.publishing).* = switch (state) {
        2 => .connected,
        3 => .interrupted,
        4 => .failed,
        else => return,
    };
    const both: Link = if (call.receiving == .failed or call.publishing == .failed) .failed else if (call.receiving == .interrupted or call.publishing == .interrupted) .interrupted else call.receiving;
    if (both == call.told) return;
    call.told = both;
    const host = adapter.host;
    host.connection.?(host.ctx, call.session.id, switch (both) {
        .new => return,
        .connected => c.ZRTC_CONNECTION_CONNECTED,
        .interrupted => c.ZRTC_CONNECTION_CONNECTING,
        .failed => c.ZRTC_CONNECTION_FAILED,
    });
}

/// Of the codecs that the server offers, only those that calls use are taken.
fn transceiverAdded(_: *Object, transceiver: *Object, _: *SfuCall) callconv(.c) void {
    PeerAdapter.receiveOnly(transceiver);
}

fn padAdded(_: *Object, pad: *Object, call: *SfuCall) callconv(.c) void {
    const gst = &adapter.gst.?;
    const core = &gst.core;
    const session = call.session;
    var transceiver: ?*Object = null;
    core.g_object_get(pad, "transceiver", &transceiver, @as(?*anyopaque, null));
    const known = transceiver orelse return PeerAdapter.ignore(session, pad);
    defer core.gst_object_unref(known);
    var index: c_uint = 0;
    core.g_object_get(known, "mlineindex", &index, @as(?*anyopaque, null));
    if (index >= call.lines.len) return PeerAdapter.ignore(session, pad);
    const line = &call.lines[index];
    const player = PeerAdapter.playerFor(pad) orelse return PeerAdapter.ignore(session, pad);
    const screen = core.gst_bin_get_by_name(player, "screen");
    if (screen) |sink| {
        _ = core.g_signal_connect_data(sink, "handoff", &pictureCame, line, null, 0);
        core.gst_object_unref(sink);
    }
    // Until it is known who this is.
    PeerAdapter.setMute(player, true);
    if (!PeerAdapter.play(session, pad, player)) {
        if (screen == null) session.speaker_failed.store(true, .release);
        return PeerAdapter.ignore(session, pad);
    }
    const old = old: {
        // `bind` finds it from now on, or has said before what to do.
        call.mutex.lockUncancelable(adapter.io);
        defer call.mutex.unlock(adapter.io);
        PeerAdapter.setMute(player, line.track == no_slot);
        defer line.player = player;
        break :old line.player;
    };
    // GStreamer before 1.26 makes a new pad for each track that a line is used for.
    if (old) |replaced| PeerAdapter.retire(session, replaced);
}

fn pictureCame(_: *Object, buffer: *Object, pad: *Object, line: *Line) callconv(.c) void {
    const call = line.call;
    call.mutex.lockUncancelable(adapter.io);
    defer call.mutex.unlock(adapter.io);
    if (line.changed_ms) |changed| if (call.now() - changed < settle_ms) return;
    if (line.track != no_slot) PeerAdapter.showPicture(call.session.id, line.track, buffer, pad);
}

/// The speaker is another one now.
pub fn eachPlayer(call: *SfuCall, context: anytype, comptime do: fn (@TypeOf(context), *Object) void) void {
    call.mutex.lockUncancelable(adapter.io);
    defer call.mutex.unlock(adapter.io);
    for (&call.lines) |*line| if (line.player) |player| do(context, player);
}
