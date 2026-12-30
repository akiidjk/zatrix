//! The media of `zatrix-rtc-peer`, behind the functions of `native/rtc/common/adapter.h`. miniaudio lists the
//! sound devices and measures the microphone of the preview, V4L2 lists the cameras, and the GStreamer of
//! the system captures, sends and plays. Without its `webrtcbin` a call fails as unavailable.
//!
//! Every command runs under `control`, and so does the watcher, which hears of errors. The threads of
//! GStreamer never take it, as a command waits for them. They only read what is set before they start.
//!
//! Descriptions, candidates and credentials pass through here and are never written to a log.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("rtc_adapter");
const Cameras = @import("Cameras.zig");
const GStreamer = @import("GStreamer.zig");
const ScreenPortal = @import("ScreenPortal.zig");
const Sdp = @import("Sdp.zig");
const SfuCall = @import("SfuCall.zig");
const PeerAdapter = @This();
const Io = std.Io;
const Text = []const u8;
const Object = GStreamer.Object;
const gpa = std.heap.c_allocator;

/// Never listed. As a device it is a tone or a moving picture, and as a speaker nothing, so that tests can
/// call each other without any. As the source of a shared screen it is a test card, without asking anybody.
pub const test_device = "zatrix-test";

const max_id = 256;
pub const local_slot = 0;
const remote_slot = 1;
pub const local_screen_slot = 2;
const remote_screen_slot = 3;
/// Tracks without pictures have no mailbox.
const local_sound = 0xfe;
const remote_sound = 0xff;
const stream_name = "zatrix";
pub const screen_stream_name = "zatrix-screen";
const default_audio_payload = 111;
const default_video_payload = 96;
const watch_ms = 100;

pub const Name = struct {
    buffer: [max_id:0]u8 = @splat(0),

    fn init(text: Text) Name {
        var name: Name = .{};
        // One that is too long names no device, and stands for the default.
        if (text.len <= max_id) @memcpy(name.buffer[0..text.len], text);
        return name;
    }

    pub fn get(name: *const Name) [:0]const u8 {
        return std.mem.span(@as([*:0]const u8, &name.buffer));
    }

    fn isTest(name: *const Name) bool {
        return std.mem.eql(u8, name.get(), test_device);
    }
};

/// Puts the pictures of one element into the mailbox of a track. Its element ends before it does.
const Screen = struct { session: *const Session, track: u64 };

/// What the microphone of the preview heard since the last report.
const Meter = struct { peak: f32 = 0, frames: u32 = 0, level: u8 = 0 };

const Way = struct {
    /// Encodes and sends, for as long as the session.
    sender: ?*Object = null,
    /// Captures, and is only there while it does.
    source: ?*Object = null,
    is_wanted: bool = false,
    /// The peer answered an offer that has it.
    is_agreed: bool = false,
};

/// What the user shares, from the question to the end.
const Share = struct {
    /// Null for what needs no question: the test card, and X11 without a portal.
    portal: ?*ScreenPortal = null,
    is_test: bool = false,
    /// There is a track of it.
    is_shown: bool = false,
};

/// A call, or the camera of the preview, which has session zero and no `webrtc`.
pub const Session = struct {
    id: u64,
    pipeline: *Object,
    bus: *Object,
    webrtc: ?*Object = null,
    /// Null in a direct call.
    sfu: ?*SfuCall = null,
    microphone: Way = .{},
    camera: Way = .{},
    screen: Way = .{},
    share: ?Share = null,
    has_video: bool = false,
    audio_payload: u8 = 0,
    video_payload: u8 = 0,
    relay_only: bool = false,
    is_held: std.atomic.Value(bool) = .init(false),
    is_over: bool = false,
    /// By slot.
    screens: [4]Screen = undefined,
    /// The first sound and the first two videos are played.
    has_remote_sound: std.atomic.Value(bool) = .init(false),
    has_remote_camera: std.atomic.Value(bool) = .init(false),
    has_remote_screen: std.atomic.Value(bool) = .init(false),
    speaker_failed: std.atomic.Value(bool) = .init(false),
    has_local: bool = false,
    /// An offer after the first one, which WebRTC only gets with its answer, as it cannot take one back.
    pending: ?*GStreamer.Description = null,
    /// The names of the parts of the description, by their number. Written before candidates come.
    mids: [Sdp.max_sections]Name = @splat(.{}),
    remote_mids: [Sdp.max_sections]Name = @splat(.{}),

    fn trackOf(session: *const Session, slot: u64) u64 {
        return session.id << 8 | slot;
    }
};

host: *const c.zrtc_host,
io: Io,
control: Io.Mutex = .init,
gst: ?GStreamer = null,
has_looked: bool = false,
watcher: ?std.Thread = null,
is_ending: std.atomic.Value(bool) = .init(false),
/// By `zrtc_device_kind`. `speaker_lock` guards the speaker slot, which GStreamer's `padAdded` reads too.
selected: [3]Name = @splat(.{}),
speaker_lock: Io.Mutex = .init,
/// Names of devices are those of PulseAudio, or else of ALSA.
uses_pulse: std.atomic.Value(bool) = .init(true),
session: ?*Session = null,
meter: Meter = .{},
microphone: ?*Microphone = null,

/// One per process, as the helper has one adapter.
pub var self: PeerAdapter = undefined;

pub fn create(host: [*c]const c.zrtc_host, out: [*c]c.zrtc_adapter) callconv(.c) bool {
    self = .{ .host = host, .io = Io.Threaded.global_single_threaded.io() };
    out.*.ctx = &self;
    out.*.enumerate = enumerate;
    out.*.select_device = selectDevice;
    out.*.preview = preview;
    out.*.open_peer = openPeer;
    out.*.create_offer = createOffer;
    out.*.create_answer = createAnswer;
    out.*.remote_description = remoteDescription;
    out.*.remote_candidate = remoteCandidate;
    // `restart_ice` stays empty: webrtcbin has no such restart. libnice tries the known ways again by itself,
    // and the rules end a call that does not come back.
    out.*.set_enabled = setEnabled;
    out.*.set_hold = setHold;
    out.*.start_share = startShare;
    out.*.stop_share = stopShare;
    out.*.connect_sfu = connectSfu;
    out.*.disconnect_sfu = close;
    out.*.set_subscription = setSubscription;
    out.*.close = close;
    out.*.destroy = destroy;
    return true;
}

fn lock() void {
    self.control.lockUncancelable(self.io);
}

fn unlock() void {
    self.control.unlock(self.io);
}

pub fn toC(text: Text) c.zrtc_text {
    return .{ .ptr = text.ptr, .len = text.len };
}

fn fromC(text: c.zrtc_text) Text {
    return if (text.len == 0) "" else text.ptr[0..text.len];
}

// Devices

const Microphone = opaque {};
extern fn zatrix_devices_list(found: *const fn (*Found, c_int, [*:0]const u8, [*:0]const u8, c_int) callconv(.c) void, user: *Found) c_int;
extern fn zatrix_microphone_open(input: c_int, id: [*:0]const u8, take: *const fn (*Meter, [*]const f32, u32) callconv(.c) void, user: *Meter) ?*Microphone;
extern fn zatrix_device_start(device: *Microphone) c_int;
extern fn zatrix_device_close(device: *Microphone) void;

const Found = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    list: std.ArrayList(c.zrtc_device) = .empty,

    fn add(found: *Found, kind: c.zrtc_device_kind, id: Text, name: Text, is_default: bool) !void {
        const a = found.arena.allocator();
        try found.list.append(a, .{ .kind = kind, .id = toC(try a.dupe(u8, id)), .name = toC(try a.dupe(u8, if (name.len > 0) name else id)), .is_default = is_default });
    }

    fn sound(found: *Found, kind: c_int, id: [*:0]const u8, name: [*:0]const u8, is_default: c_int) callconv(.c) void {
        found.add(if (kind == 0) c.ZRTC_DEVICE_MICROPHONE else c.ZRTC_DEVICE_SPEAKER, std.mem.span(id), std.mem.span(name), is_default != 0) catch {};
    }
};

fn enumerate(_: ?*anyopaque) callconv(.c) void {
    lock();
    defer unlock();
    listDevices();
}

fn listDevices() void {
    var found: Found = .{};
    defer found.arena.deinit();
    const backend = zatrix_devices_list(Found.sound, &found);
    if (backend != 0) self.uses_pulse.store(backend == 1, .release);
    var cameras: Cameras = .{};
    var is_first = true;
    while (cameras.next(self.io)) |camera| {
        found.add(c.ZRTC_DEVICE_CAMERA, camera.id(), camera.name(), is_first) catch {};
        is_first = false;
    }
    self.host.devices.?(self.host.ctx, found.list.items.ptr, found.list.items.len);
}

fn selectDevice(_: ?*anyopaque, kind: c.zrtc_device_kind, id: c.zrtc_text) callconv(.c) void {
    lock();
    defer unlock();
    const next: Name = .init(fromC(id));
    const known = &self.selected[kind];
    if (std.mem.eql(u8, known.get(), next.get())) return;
    if (kind == c.ZRTC_DEVICE_SPEAKER) {
        self.speaker_lock.lockUncancelable(self.io);
        known.* = next;
        self.speaker_lock.unlock(self.io);
    } else known.* = next;
    const session = self.session orelse return;
    switch (kind) {
        c.ZRTC_DEVICE_MICROPHONE => if (session.webrtc == null) {
            closeMicrophone();
            openMicrophone() catch refuse(session, c.ZRTC_TRACK_MICROPHONE);
        } else if (session.microphone.source != null) {
            stopSource(session, &session.microphone);
            startMicrophone(session);
        },
        c.ZRTC_DEVICE_CAMERA => if (session.camera.source != null) {
            stopCamera(session);
            startCamera(session);
        },
        // PulseAudio moves what is playing. ponytail: ALSA uses the new one from the next call on.
        else => {
            const uses_pulse = self.uses_pulse.load(.acquire);
            var buffer: [max_id + 8]u8 = undefined;
            if (!uses_pulse or known.isTest()) return;
            const name = soundName(&buffer, known, uses_pulse);
            if (session.sfu) |sfu| return sfu.eachPlayer(name, setSpeaker);
            if (self.gst != null) setSpeaker(name, session.pipeline);
        },
    }
}

fn setSpeaker(name: [*:0]const u8, bin: *Object) void {
    self.gst.?.setText(bin, "speaker", "device", name);
}

/// The name for an element of GStreamer. ALSA of miniaudio leaves out how to open the device.
fn soundName(buffer: *[max_id + 8]u8, name: *const Name, uses_pulse: bool) [*:0]const u8 {
    if (uses_pulse or !std.mem.startsWith(u8, name.get(), ":")) return name.get().ptr;
    return (std.fmt.bufPrintSentinel(buffer, "plughw{s}", .{name.get()}, 0) catch unreachable).ptr;
}

// The preview

fn preview(_: ?*anyopaque, enabled: bool) callconv(.c) void {
    lock();
    defer unlock();
    if (self.session) |session| {
        // A call has the devices.
        if (session.webrtc != null) return;
        if (enabled) return;
        endPreview();
        return;
    }
    if (!enabled) return endPreview();
    // First, as a sound server can keep this waiting, and the camera must not run meanwhile.
    const has_sound = if (openMicrophone()) true else |_| false;
    // Without GStreamer there is still the microphone.
    const session = openSession(0) catch null;
    if (session) |opened| {
        opened.camera.is_wanted = true;
        startCamera(opened);
    } else if (has_sound) self.host.permission_denied.?(self.host.ctx, 0, c.ZRTC_TRACK_CAMERA);
    if (has_sound) return;
    if (session == null or session.?.camera.source == null) {
        endPreview();
        return self.host.failed.?(self.host.ctx, 0, c.ZRTC_FAILURE_UNAVAILABLE);
    }
    self.host.permission_denied.?(self.host.ctx, 0, c.ZRTC_TRACK_MICROPHONE);
}

fn endPreview() void {
    if (self.session) |session| if (session.webrtc == null) endSession(session);
    closeMicrophone();
}

fn openMicrophone() error{Failed}!void {
    const system = 0;
    const silent = 1;
    const wanted = &self.selected[c.ZRTC_DEVICE_MICROPHONE];
    self.meter = .{};
    const opened = zatrix_microphone_open(if (wanted.isTest()) silent else system, if (wanted.isTest()) "" else wanted.get().ptr, hear, &self.meter) orelse return error.Failed;
    if (zatrix_device_start(opened) == 0) {
        zatrix_device_close(opened);
        return error.Failed;
    }
    self.microphone = opened;
}

fn closeMicrophone() void {
    if (self.microphone) |opened| zatrix_device_close(opened);
    self.microphone = null;
}

/// On the thread of the microphone, which ends before `meter` is used again.
fn hear(meter: *Meter, samples: [*]const f32, count: u32) callconv(.c) void {
    for (samples[0..count]) |sample| meter.peak = @max(meter.peak, @abs(sample));
    meter.frames += count;
    if (meter.frames < 48_000 / 15) return;
    // Falls slowly, or the end of each word would look like silence.
    meter.level = @max(levelOf(meter.peak), meter.level -| 8);
    meter.peak = 0;
    meter.frames = 0;
    self.host.active_speakers.?(self.host.ctx, 0, &.{ .participant = toC(""), .level = meter.level }, 1);
}

/// From 60 dB below the loudest sound up to it, as people hear it.
fn levelOf(peak: f32) u8 {
    if (!(peak > 0.001)) return 0;
    return @trunc(std.math.clamp((20 * @log10(peak) + 60) / 60 * 100, 0, 100));
}

// Sessions

fn openSession(id: u64) error{ Unavailable, OutOfMemory }!*Session {
    if (!self.has_looked) {
        self.has_looked = true;
        self.gst = .load();
    }
    const core = if (self.gst) |*gst| &gst.core else return error.Unavailable;
    if (self.watcher == null) self.watcher = std.Thread.spawn(.{}, watch, .{}) catch return error.Unavailable;
    const session = try gpa.create(Session);
    const pipeline = core.gst_pipeline_new(null);
    session.* = .{ .id = id, .pipeline = pipeline, .bus = core.gst_pipeline_get_bus(pipeline) };
    for (&session.screens, 0..) |*screen, slot| screen.* = .{ .session = session, .track = session.trackOf(slot) };
    // Devices come and go, and their clocks with them.
    const clock = core.gst_system_clock_obtain();
    core.gst_pipeline_use_clock(pipeline, clock);
    core.gst_object_unref(clock);
    self.session = session;
    return session;
}

/// All capture and all threads of it are over when this returns.
fn endSession(session: *Session) void {
    const gst = &self.gst.?;
    // Before the goodbye, which waits for a server that takes nothing in.
    stopSource(session, &session.microphone);
    if (session.camera.source != null) stopCamera(session);
    endShare(session);
    if (session.sfu) |sfu| sfu.leave();
    _ = gst.core.gst_element_set_state(session.pipeline, GStreamer.state.none);
    if (session.sfu) |sfu| sfu.destroy();
    if (session.pending) |pending| gst.call.?.webrtc.gst_webrtc_session_description_free(pending);
    gst.core.gst_object_unref(session.bus);
    gst.core.gst_object_unref(session.pipeline);
    self.session = null;
    gpa.destroy(session);
}

/// The call with this number, unless it failed already.
fn find(id: u64) ?*Session {
    const session = self.session orelse return null;
    return if (session.webrtc != null and session.id == id and !session.is_over) session else null;
}

pub fn fail(session: *Session, reason: c.zrtc_failure_reason) void {
    if (session.is_over) return;
    session.is_over = true;
    // Nobody hears it any more, and `close` may take a while to come.
    session.microphone.is_wanted = false;
    session.camera.is_wanted = false;
    if (session.sfu) |sfu| sfu.end();
    stopSource(session, &session.microphone);
    if (session.camera.source != null) stopCamera(session);
    endShare(session);
    self.host.failed.?(self.host.ctx, session.id, reason);
}

/// It must not come on later by itself, as the app shows it as off from now on.
fn refuse(session: *Session, kind: c.zrtc_track_kind) void {
    switch (kind) {
        c.ZRTC_TRACK_MICROPHONE => session.microphone.is_wanted = false,
        c.ZRTC_TRACK_CAMERA => session.camera.is_wanted = false,
        else => {},
    }
    self.host.permission_denied.?(self.host.ctx, session.id, kind);
}

fn openPeer(_: ?*anyopaque, id: u64, options: [*c]const c.zrtc_peer_options) callconv(.c) void {
    lock();
    defer unlock();
    endPreview();
    if (self.session) |old| endSession(old);
    begin(id, options) catch refuseSession(id);
}

fn refuseSession(id: u64) void {
    if (self.session) |session| endSession(session);
    self.host.failed.?(self.host.ctx, id, c.ZRTC_FAILURE_UNAVAILABLE);
}

/// `disconnect_sfu` is `close`.
fn connectSfu(_: ?*anyopaque, id: u64, url: c.zrtc_text, token: c.zrtc_text) callconv(.c) void {
    lock();
    defer unlock();
    endPreview();
    if (self.session) |old| endSession(old);
    begin(id, &.{ .ice_servers = null, .ice_server_count = 0, .relay_only = false, .microphone = false, .camera = false, .video = false }) catch return refuseSession(id);
    const session = self.session.?;
    session.sfu = SfuCall.create(session, fromC(url), fromC(token)) catch return refuseSession(id);
}

fn setSubscription(_: ?*anyopaque, id: u64, participant: c.zrtc_text, kind: c.zrtc_track_kind, wanted: bool) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return;
    if (session.sfu) |sfu| sfu.setSubscription(fromC(participant), kind, wanted);
}

fn begin(id: u64, options: *const c.zrtc_peer_options) !void {
    const session = try openSession(id);
    const gst = &self.gst.?;
    const core = &gst.core;
    if (gst.call == null) return error.Unavailable;
    const webrtc = core.gst_element_factory_make("webrtcbin", null) orelse return error.Unavailable;
    _ = core.gst_bin_add(session.pipeline, webrtc);
    prepare(webrtc);
    gst.setNumber(webrtc, "ice-transport-policy", @intFromBool(options.relay_only));
    if (options.ice_server_count > 0) for (options.ice_servers[0..options.ice_server_count]) |server| addServer(webrtc, server);
    session.relay_only = options.relay_only;
    session.has_video = options.video or options.camera;
    session.microphone.is_wanted = options.microphone;
    session.camera.is_wanted = options.camera;
    for ([_]struct { [*:0]const u8, GStreamer.Callback }{
        .{ "on-ice-candidate", &candidateFound },
        .{ "notify::connection-state", &connectionChanged },
        .{ "pad-added", &padAdded },
        .{ "on-new-transceiver", &transceiverAdded },
    }) |signal| _ = core.g_signal_connect_data(webrtc, signal[0], signal[1], session, null, 0);
    // libnice comes as a plugin of its own, without which this fails.
    if (core.gst_element_set_state(session.pipeline, GStreamer.state.playing) == 0) return error.Unavailable;
    session.webrtc = webrtc;
    // Before the first description, whose message names the stream.
    self.host.track_added.?(self.host.ctx, id, session.trackOf(local_sound), c.ZRTC_TRACK_MICROPHONE, toC(""), true, toC(stream_name));
}

pub fn prepare(webrtc: *Object) void {
    const max_bundle = 3;
    self.gst.?.setNumber(webrtc, "bundle-policy", max_bundle);
    self.gst.?.setNumber(webrtc, "latency", 100);
}

pub fn addServer(webrtc: *Object, server: c.zrtc_ice_server) void {
    const core = &self.gst.?.core;
    var buffer: [2048]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    for (server.uris[0..server.uri_count]) |uri| {
        const url = Sdp.serverUrl(&buffer, fromC(uri), fromC(server.username), fromC(server.credential)) orelse continue;
        if (std.mem.startsWith(u8, url, "stun")) {
            core.g_object_set(webrtc, "stun-server", url.ptr, @as(?*anyopaque, null));
        } else {
            var is_known: c_int = 0;
            core.g_signal_emit_by_name(webrtc, "add-turn-server", url.ptr, &is_known);
        }
    }
}

fn close(_: ?*anyopaque, id: u64) callconv(.c) void {
    lock();
    defer unlock();
    const session = self.session orelse return;
    if (session.webrtc == null or session.id != id) return;
    endSession(session);
    self.host.closed.?(self.host.ctx, id);
}

fn destroy(_: ?*anyopaque) callconv(.c) void {
    self.is_ending.store(true, .release);
    if (self.watcher) |thread| thread.join();
    // The task of a call in a room still runs.
    lock();
    defer unlock();
    endPreview();
    if (self.session) |session| endSession(session);
}

// What is sent

/// An SFU cannot hear, so each packet says how loud it is (RFC 6464).
const level_header = ",extmap-1=(string)<\\\"\\\",urn:ietf:params:rtp-hdrext:ssrc-audio-level,\\\"vad=on\\\">";

/// Makes the part of the description for this kind, and what encodes for it.
fn addSender(session: *Session, comptime what: enum { microphone, camera, screen }, payload: u8) error{Failed}!void {
    const gst = &self.gst.?;
    const core = &gst.core;
    const way = &@field(session, @tagName(what));
    if (way.sender != null) return;
    if (what == .microphone) session.audio_payload = payload else session.video_payload = payload;
    const is_room = session.sfu != null;
    var buffer: [1024]u8 = undefined;
    // Without it in the caps, the description does not say which stream this is.
    var source_id: u32 = 0;
    self.io.random(@ptrCast(&source_id));
    // Each begins with a queue that drops what is old, as nothing is taken before the call is connected.
    const description = switch (what) {
        .microphone => std.fmt.bufPrintSentinel(&buffer, "queue leaky=downstream max-size-time=200000000 ! audioconvert ! audioresample ! audio/x-raw,rate=48000,channels=1 ! {s}" ++
            "opusenc bitrate=32000 audio-type=voice inband-fec=true packet-loss-percentage=5 ! rtpopuspay pt={d} ssrc={d} ! " ++
            "capsfilter caps=\"application/x-rtp,media=audio,encoding-name=OPUS,clock-rate=48000,encoding-params=(string)2,payload={d},ssrc=(uint){d}{s}\"", .{ if (is_room) "level audio-level-meta=true post-messages=false ! " else "", payload, source_id, payload, source_id, if (is_room) level_header else "" }, 0),
        // ponytail: a fixed rate. Follow the network once GStreamer comes with an estimator that needs no Rust plugin.
        else => std.fmt.bufPrintSentinel(&buffer, "queue leaky=downstream max-size-buffers=2 ! videoconvert ! " ++
            "vp8enc deadline=1 cpu-used=8 threads=4 end-usage=cbr target-bitrate={d} keyframe-max-dist=300 ! rtpvp8pay pt={d} ssrc={d} picture-id-mode=15-bit ! " ++
            "capsfilter caps=\"application/x-rtp,media=video,encoding-name=VP8,clock-rate=90000,payload={d},ssrc=(uint){d},rtcp-fb-nack=(boolean)true,rtcp-fb-nack-pli=(boolean)true,rtcp-fb-ccm-fir=(boolean)true\"", .{ @as(u32, if (what == .screen) 2_000_000 else if (is_room) 800_000 else 1_200_000), payload, source_id, payload, source_id }, 0),
    } catch unreachable;
    const sender = gst.parseBin(description.ptr) orelse return error.Failed;
    _ = core.gst_bin_add(session.pipeline, sender);
    way.sender = sender;
    const sink = core.gst_element_request_pad_simple(session.webrtc.?, "sink_%u") orelse return error.Failed;
    defer core.gst_object_unref(sink);
    core.g_object_set(sink, "msid", @as([*:0]const u8, if (what == .screen) screen_stream_name else stream_name), @as(?*anyopaque, null));
    const source = core.gst_element_get_static_pad(sender, "src") orelse return error.Failed;
    defer core.gst_object_unref(source);
    if (core.gst_pad_link(source, sink) != 0) return error.Failed;
    var transceiver: ?*Object = null;
    core.g_object_get(sink, "transceiver", &transceiver, @as(?*anyopaque, null));
    if (transceiver) |found| {
        const only_send = 2;
        if (what != .microphone) sendAgain(found);
        if (is_room) gst.setNumber(found, "direction", only_send);
        core.gst_object_unref(found);
    }
    if (core.gst_element_sync_state_with_parent(sender) == 0) return error.Failed;
}

/// Lost packets of pictures.
fn sendAgain(transceiver: *Object) void {
    self.gst.?.setNumber(transceiver, "do-nack", 1);
}

/// For one that an SFU offers. Only the codecs that `playerFor` knows are agreed to.
pub fn receiveOnly(transceiver: *Object) void {
    const video = 2;
    const core = &self.gst.?.core;
    var kind: c_int = 0;
    core.g_object_get(transceiver, "kind", &kind, @as(?*anyopaque, null));
    if (kind == video) sendAgain(transceiver);
    const caps = core.gst_caps_from_string(if (kind == video)
        "application/x-rtp,media=video,encoding-name=VP8,clock-rate=90000"
    else
        "application/x-rtp,media=audio,encoding-name=OPUS,clock-rate=48000") orelse return;
    defer core.gst_mini_object_unref(caps);
    core.g_object_set(transceiver, "codec-preferences", caps, @as(?*anyopaque, null));
}

/// Also one for a video that only the peer sends, which has no sender here.
fn transceiverAdded(_: *Object, transceiver: *Object, _: *Session) callconv(.c) void {
    const video = 2;
    var kind: c_int = 0;
    self.gst.?.core.g_object_get(transceiver, "kind", &kind, @as(?*anyopaque, null));
    if (kind == video) sendAgain(transceiver);
}

/// Opens what is wanted and has a sender.
fn startSources(session: *Session) void {
    if (session.is_over or session.is_held.load(.acquire)) return;
    if (session.microphone.is_wanted and session.microphone.source == null and session.microphone.sender != null) startMicrophone(session);
    if (session.camera.is_wanted and session.camera.source == null and session.camera.sender != null) startCamera(session);
    if (session.screen.is_wanted and session.screen.source == null and session.screen.sender != null) startScreen(session);
}

fn startMicrophone(session: *Session) void {
    const gst = &self.gst.?;
    const wanted = &self.selected[c.ZRTC_DEVICE_MICROPHONE];
    const uses_pulse = self.uses_pulse.load(.acquire);
    const element = if (wanted.isTest()) "audiotestsrc is-live=true ! identity" else if (uses_pulse) "pulsesrc name=device client-name=Zatrix" else "alsasrc name=device";
    const source = gst.parseBin(element) orelse return refuse(session, c.ZRTC_TRACK_MICROPHONE);
    var buffer: [max_id + 8]u8 = undefined;
    if (!wanted.isTest() and wanted.get().len > 0) gst.setText(source, "device", "device", soundName(&buffer, wanted, uses_pulse));
    if (startSource(session, &session.microphone, source)) return;
    refuse(session, c.ZRTC_TRACK_MICROPHONE);
}

/// For the user, and for the user and the peer.
const for_user = "queue leaky=downstream max-size-buffers=1 ! videoconvert ! video/x-raw,format=BGRA ! fakesink name=screen sync=false async=false signal-handoffs=true";
const for_both = "tee name=both both. ! " ++ for_user ++ " both. ! queue leaky=downstream max-size-buffers=1";

fn startCamera(session: *Session) void {
    const gst = &self.gst.?;
    const wanted = &self.selected[c.ZRTC_DEVICE_CAMERA];
    var path = wanted.*;
    if (path.get().len == 0) {
        var cameras: Cameras = .{};
        const first = cameras.next(self.io) orelse return refuse(session, c.ZRTC_TRACK_CAMERA);
        path = .init(first.id());
    }
    // Named elements only (never `decodebin`, which fails to autoplug MJPEG inside a ghosted bin).
    // 720p at 30 fps is usually MJPEG on USB webcams; fall back to raw YUV when MJPEG or `jpegdec` is absent.
    const mjpeg = "v4l2src name=device ! image/jpeg,width=[320,1280],height=[180,720],framerate=[15/1,60/1] ! jpegdec";
    const raw = "v4l2src name=device ! video/x-raw,width=[320,1280],height=[180,720],framerate=[15/1,60/1]";
    const raw_any = "v4l2src name=device ! video/x-raw";
    const pattern = "videotestsrc is-live=true pattern=ball ! video/x-raw,width=640,height=360,framerate=30/1";
    const shape = " ! videoconvert ! videoscale ! video/x-raw,format=I420,width=[1,1280],height=[1,720],pixel-aspect-ratio=1/1 ! ";
    const is_preview = session.webrtc == null;
    const is_test = path.isTest();
    const has_mjpeg = !is_test and Cameras.supportsMjpeg(path.get().ptr);
    const candidates: []const [*:0]const u8 = if (is_test)
        if (is_preview) &.{pattern ++ shape ++ for_user} else &.{pattern ++ shape ++ for_both}
    else if (has_mjpeg)
        if (is_preview) &.{ mjpeg ++ shape ++ for_user, raw ++ shape ++ for_user, raw_any ++ shape ++ for_user } else &.{ mjpeg ++ shape ++ for_both, raw ++ shape ++ for_both, raw_any ++ shape ++ for_both }
    else if (is_preview)
        &.{ raw ++ shape ++ for_user, raw_any ++ shape ++ for_user }
    else
        &.{ raw ++ shape ++ for_both, raw_any ++ shape ++ for_both };

    for (candidates) |description| {
        const source = gst.parseBin(description) orelse continue;
        if (!is_test) gst.setText(source, "device", "device", path.get().ptr);
        connectScreen(source, &session.screens[local_slot]);
        // First, as pictures of an unknown track are dropped.
        self.host.track_added.?(self.host.ctx, session.id, session.trackOf(local_slot), c.ZRTC_TRACK_CAMERA, toC(""), true, toC(stream_name));
        if (startSource(session, &session.camera, source)) return;
        self.host.track_removed.?(self.host.ctx, session.id, session.trackOf(local_slot));
    }
    refuse(session, c.ZRTC_TRACK_CAMERA);
}

/// Takes `source`. False if its device does not open.
fn startSource(session: *Session, way: *Way, source: *Object) bool {
    const gst = &self.gst.?;
    const core = &gst.core;
    _ = core.gst_bin_add(session.pipeline, source);
    way.source = source;
    if (core.gst_element_get_static_pad(source, "src")) |pad| {
        // The end of a device is not the end of the call.
        _ = core.gst_pad_add_probe(pad, GStreamer.probe_events, dropEnd, null, null);
        core.gst_object_unref(pad);
    }
    const is_linked = if (way.sender) |sender| gst.link(source, sender) else true;
    const starts = is_linked and core.gst_element_set_state(source, GStreamer.state.ready) != 0 and
        (if (session.webrtc == null) core.gst_element_set_state(session.pipeline, GStreamer.state.playing) != 0 else core.gst_element_sync_state_with_parent(source) != 0);
    if (!starts) stopSource(session, way);
    return starts;
}

/// The device is free when this returns.
fn stopSource(session: *Session, way: *Way) void {
    const source = way.source orelse return;
    const core = &self.gst.?.core;
    way.source = null;
    _ = core.gst_element_set_state(source, GStreamer.state.none);
    // Unlinks it too.
    _ = core.gst_bin_remove(session.pipeline, source);
}

fn stopCamera(session: *Session) void {
    stopSource(session, &session.camera);
    self.host.track_removed.?(self.host.ctx, session.id, session.trackOf(local_slot));
}

fn dropEnd(_: *Object, info: *GStreamer.ProbeInfo, _: ?*anyopaque) callconv(.c) c_int {
    return passUnless(info, GStreamer.event_eos);
}

fn dropReconfigure(_: *Object, info: *GStreamer.ProbeInfo, _: ?*anyopaque) callconv(.c) c_int {
    return passUnless(info, GStreamer.event_reconfigure);
}

fn passUnless(info: *GStreamer.ProbeInfo, unwanted: c_int) c_int {
    const drop = 0;
    const ok = 1;
    const event: *GStreamer.Event = @ptrCast(@alignCast(info.data orelse return ok));
    return if (event.type == unwanted) drop else ok;
}

fn setEnabled(_: ?*anyopaque, id: u64, kind: c.zrtc_track_kind, enabled: bool) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return;
    switch (kind) {
        c.ZRTC_TRACK_MICROPHONE => {
            session.microphone.is_wanted = enabled;
            if (!enabled) stopSource(session, &session.microphone);
        },
        c.ZRTC_TRACK_CAMERA => {
            session.camera.is_wanted = enabled;
            if (!enabled and session.camera.source != null) stopCamera(session);
            // The call began without pictures, so the peer has to agree to them first. Later they are only
            // sent or not, which needs no new offer.
            if (enabled and !session.has_video) {
                session.has_video = true;
                if (session.has_local) negotiate(session);
            }
        },
        else => {},
    }
    startSources(session);
    if (session.sfu) |sfu| {
        // Also without a microphone, so that nothing is said before the server knows of it.
        if (!session.has_local) sfu.negotiate();
        sfu.tellMutes();
    }
}

/// The peer has to agree to something new.
fn negotiate(session: *Session) void {
    if (session.sfu) |sfu| sfu.negotiate() else self.host.negotiation_needed.?(self.host.ctx, session.id);
}

/// ponytail: nothing is captured or played, but the peer may go on sending. Offer `inactive` to save that.
fn setHold(_: ?*anyopaque, id: u64, held: bool) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return;
    // Only `SfuCall` knows whom to play. The app does not hold calls in rooms.
    if (session.sfu != null) return;
    session.is_held.store(held, .release);
    const gst = &self.gst.?;
    setMute(session.pipeline, held);
    // The desktop asks only once, so a shared screen goes on and leads nowhere.
    if (session.screen.source) |source| if (gst.core.gst_bin_get_by_name(source, "gate")) |gate| {
        gst.setNumber(gate, "drop", @intFromBool(held));
        gst.core.gst_object_unref(gate);
    };
    if (!held) return startSources(session);
    stopSource(session, &session.microphone);
    if (session.camera.source != null) stopCamera(session);
}

// The shared screen

fn startShare(_: ?*anyopaque, id: u64, source: c.zrtc_text) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return self.host.permission_denied.?(self.host.ctx, id, c.ZRTC_TRACK_SCREEN);
    if (session.share != null) return;
    session.share = .{ .is_test = std.mem.eql(u8, fromC(source), test_device) };
    if (session.share.?.is_test) return showShare(session);
    // Nobody is asked for pictures that then cannot be taken.
    if (builtin.os.tag == .linux) if (self.gst.?.parseBin("pipewiresrc")) |found| {
        self.gst.?.core.gst_object_unref(found);
        session.share.?.portal = .start(self.io);
    };
    // The watcher sees what the user says.
    if (session.share.?.portal == null) grabInstead(session);
}

fn stopShare(_: ?*anyopaque, id: u64) callconv(.c) void {
    lock();
    defer unlock();
    endShare(find(id) orelse return);
}

/// Without a portal, X11 gives the whole screen to every program.
fn grabInstead(session: *Session) void {
    if (ScreenPortal.canGrab()) return showShare(session);
    refuseShare(session);
}

fn refuseShare(session: *Session) void {
    endShare(session);
    refuse(session, c.ZRTC_TRACK_SCREEN);
}

/// It may be captured now. The peer has to agree to it once in a call, as to pictures that come later.
fn showShare(session: *Session) void {
    session.share.?.is_shown = true;
    session.screen.is_wanted = true;
    // Before the offer, whose message names the stream.
    self.host.track_added.?(self.host.ctx, session.id, session.trackOf(local_screen_slot), c.ZRTC_TRACK_SCREEN, toC(""), true, toC(screen_stream_name));
    if (session.has_local and !session.screen.is_agreed) negotiate(session);
    startSources(session);
}

/// The desktop shows it as shared until this returns.
fn endShare(session: *Session) void {
    const share = session.share orelse return;
    session.share = null;
    session.screen.is_wanted = false;
    stopSource(session, &session.screen);
    if (share.is_shown) self.host.track_removed.?(self.host.ctx, session.id, session.trackOf(local_screen_slot));
    // It has the file that the source read.
    if (share.portal) |portal| portal.stop();
}

fn startScreen(session: *Session) void {
    const gst = &self.gst.?;
    const share = session.share.?;
    const shape = " ! valve name=gate ! videoconvert ! videoscale ! video/x-raw,format=I420,width=[1,1920],height=[1,1080],pixel-aspect-ratio=1/1 ! " ++ for_both;
    var buffer: [1024]u8 = undefined;
    const description: [*:0]const u8 = if (share.is_test)
        "videotestsrc is-live=true pattern=smpte ! video/x-raw,width=640,height=360,framerate=15/1" ++ shape
    else if (share.portal) |portal|
        // A screen where nothing moves sends nothing, and the peer may have lost the last picture.
        (std.fmt.bufPrintSentinel(&buffer, "pipewiresrc fd={d} path={d} do-timestamp=true keepalive-time=1000 ! videorate drop-only=true ! capsfilter caps=\"video/x-raw,framerate=30/1;video/x-raw,framerate=[1/1,30/1]\"" ++ shape, .{ portal.fd, portal.node }, 0) catch unreachable).ptr
    else
        "ximagesrc use-damage=false show-pointer=true ! video/x-raw,framerate=15/1" ++ shape;
    const source = gst.parseBin(description) orelse return refuseShare(session);
    if (gst.core.gst_bin_get_by_name(source, "gate")) |gate| {
        defer gst.core.gst_object_unref(gate);
        if (gst.core.gst_element_get_static_pad(gate, "src")) |pad| {
            // Each new description asks for the format again. PipeWire would then leave the screen and come back.
            _ = gst.core.gst_pad_add_probe(pad, GStreamer.probe_events_upstream, dropReconfigure, null, null);
            gst.core.gst_object_unref(pad);
        }
    }
    connectScreen(source, &session.screens[local_screen_slot]);
    // ponytail: PipeWire waits up to 30 seconds for a desktop that shares and then sends nothing, and the commands
    // wait with it. Start it on another thread if a desktop does that.
    if (!startSource(session, &session.screen, source)) refuseShare(session);
}

/// Sees what the user said, and what the desktop did later.
fn followShare(session: *Session) void {
    const share = &(session.share orelse return);
    const portal = share.portal orelse return;
    switch (portal.state.load(.acquire)) {
        .asking => {},
        .ready => if (!share.is_shown) showShare(session),
        .refused, .ended => refuseShare(session),
        .unavailable => {
            share.portal = null;
            portal.stop();
            grabInstead(session);
        },
    }
}

// Descriptions

fn createOffer(_: ?*anyopaque, id: u64) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return;
    offer(session) catch fail(session, c.ZRTC_FAILURE_NEGOTIATION);
}

pub fn offer(session: *Session) !void {
    const gst = &self.gst.?;
    try addSender(session, .microphone, default_audio_payload);
    // No number may mean two things in one call.
    const video_payload: u8 = if (session.video_payload != 0) session.video_payload else if (session.audio_payload == default_video_payload) default_video_payload + 1 else default_video_payload;
    if (session.has_video) try addSender(session, .camera, video_payload);
    if (session.screen.is_wanted) try addSender(session, .screen, video_payload);
    startSources(session);
    if (session.is_over) return;
    const made = gst.create(session.webrtc.?, true) orelse return error.Failed;
    if (session.has_local) {
        if (session.pending) |old| gst.call.?.webrtc.gst_webrtc_session_description_free(old);
        session.pending = made;
        return tell(session, made, c.ZRTC_DESCRIPTION_OFFER);
    }
    defer gst.call.?.webrtc.gst_webrtc_session_description_free(made);
    try tell(session, made, c.ZRTC_DESCRIPTION_OFFER);
    session.has_local = true;
    if (!gst.set(session.webrtc.?, true, made)) return error.Failed;
}

fn createAnswer(_: ?*anyopaque, id: u64) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return;
    answer(session) catch fail(session, c.ZRTC_FAILURE_NEGOTIATION);
}

fn answer(session: *Session) !void {
    const gst = &self.gst.?;
    const made = gst.create(session.webrtc.?, false) orelse return error.Failed;
    defer gst.call.?.webrtc.gst_webrtc_session_description_free(made);
    try tell(session, made, c.ZRTC_DESCRIPTION_ANSWER);
    session.has_local = true;
    if (!gst.set(session.webrtc.?, true, made)) return error.Failed;
}

/// Before WebRTC gets it, as candidates follow at once.
fn tell(session: *Session, made: *GStreamer.Description, kind: c.zrtc_description_kind) !void {
    const gst = &self.gst.?;
    const raw = gst.call.?.sdp.gst_sdp_message_as_text(made.sdp) orelse return error.Failed;
    const text = std.mem.span(raw);
    defer {
        std.crypto.secureZero(u8, text);
        gst.core.g_free(raw);
    }
    keepNames(&session.mids, Sdp.parse(text));
    const kept = try Sdp.forPeerAlloc(gpa, text, session.relay_only);
    defer {
        std.crypto.secureZero(u8, kept);
        gpa.free(kept);
    }
    if (session.sfu) |sfu| return sfu.tellOffer(kept);
    self.host.local_description.?(self.host.ctx, session.id, kind, toC(kept));
}

pub fn keepNames(names: *[Sdp.max_sections]Name, sdp: Sdp) void {
    for (sdp.sections(), names[0..sdp.len]) |section, *name| {
        // Its candidates may be on their way on another thread, and a name never changes.
        if (name.get().len == 0) name.* = .init(section.mid);
    }
}

fn remoteDescription(_: ?*anyopaque, id: u64, kind: c.zrtc_description_kind, sdp: c.zrtc_text) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return;
    if (kind == c.ZRTC_DESCRIPTION_ROLLBACK) {
        if (session.pending) |old| self.gst.?.call.?.webrtc.gst_webrtc_session_description_free(old);
        session.pending = null;
        return;
    }
    accept(session, kind == c.ZRTC_DESCRIPTION_OFFER, fromC(sdp)) catch fail(session, c.ZRTC_FAILURE_NEGOTIATION);
}

pub fn accept(session: *Session, is_offer: bool, sdp: Text) !void {
    const gst = &self.gst.?;
    const text = try gpa.dupeSentinel(u8, sdp, 0);
    defer {
        std.crypto.secureZero(u8, text);
        gpa.free(text);
    }
    const parsed = Sdp.parse(text);
    const description = gst.describe(is_offer, text.ptr) orelse return error.Failed;
    defer gst.call.?.webrtc.gst_webrtc_session_description_free(description);
    if (is_offer) {
        // The numbers of the codecs are those of the offer.
        if (parsed.payloadOf(.audio)) |payload| try addSender(session, .microphone, payload);
        if (parsed.payloadOf(.video)) |payload| {
            session.has_video = true;
            try addSender(session, .camera, payload);
        }
    } else if (session.pending) |pending| {
        session.pending = null;
        defer gst.call.?.webrtc.gst_webrtc_session_description_free(pending);
        if (!gst.set(session.webrtc.?, true, pending)) return error.Failed;
    }
    if (!gst.set(session.webrtc.?, false, description)) return error.Failed;
    keepNames(&session.remote_mids, parsed);
    if (!is_offer) session.screen.is_agreed = session.screen.sender != null;
    startSources(session);
}

fn remoteCandidate(_: ?*anyopaque, id: u64, candidate: [*c]const c.zrtc_candidate) callconv(.c) void {
    lock();
    defer unlock();
    const session = find(id) orelse return;
    addCandidate(session.webrtc.?, &session.remote_mids, fromC(candidate.*.candidate), fromC(candidate.*.sdp_mid), std.math.cast(u32, candidate.*.sdp_m_line_index));
}

/// `names` are those of the remote description.
pub fn addCandidate(webrtc: *Object, names: *const [Sdp.max_sections]Name, text: Text, mid: Text, line_index: ?u32) void {
    var buffer: [2049]u8 = undefined;
    // An empty one ends the list, which nobody waits for: a call that finds no way has a time limit.
    if (text.len == 0 or text.len >= buffer.len) return;
    const line = std.fmt.bufPrintSentinel(&buffer, "{s}", .{text}, 0) catch return;
    const index: u32 = for (names, 0..) |*name, at| {
        if (mid.len > 0 and std.mem.eql(u8, name.get(), mid)) break @intCast(at);
    } else line_index orelse return;
    self.gst.?.core.g_signal_emit_by_name(webrtc, "add-ice-candidate", @as(c_uint, index), line.ptr);
}

// What GStreamer says, on its own threads

fn candidateFound(webrtc: *Object, index: c_uint, candidate: [*:0]const u8, session: *Session) callconv(.c) void {
    var buffer: [512]u8 = undefined;
    const text = std.mem.span(candidate);
    const shown = if (session.relay_only) Sdp.relayedCandidate(&buffer, text) orelse return else text;
    if (shown.len == 0) return;
    if (session.sfu) |sfu| return sfu.tellCandidate(webrtc, index, shown);
    const mid: Text = if (index < session.mids.len) session.mids[index].get() else "";
    self.host.local_candidate.?(self.host.ctx, session.id, &.{
        .candidate = toC(shown),
        .sdp_mid = if (mid.len > 0) toC(mid) else .{ .ptr = null, .len = 0 },
        .sdp_m_line_index = index,
    });
}

fn connectionChanged(webrtc: *Object, _: ?*anyopaque, session: *Session) callconv(.c) void {
    if (session.sfu) |sfu| return sfu.tellConnection(webrtc);
    var now: c_int = 0;
    self.gst.?.core.g_object_get(webrtc, "connection-state", &now, @as(?*anyopaque, null));
    self.host.connection.?(self.host.ctx, session.id, switch (now) {
        1 => c.ZRTC_CONNECTION_CONNECTING,
        2 => c.ZRTC_CONNECTION_CONNECTED,
        3 => c.ZRTC_CONNECTION_DISCONNECTED,
        4 => c.ZRTC_CONNECTION_FAILED,
        else => return,
    });
}

/// The peer sends sound or pictures.
fn padAdded(_: *Object, pad: *Object, session: *Session) callconv(.c) void {
    const gst = &self.gst.?;
    const core = &gst.core;
    const kind = kindOf(pad) orelse return ignore(session, pad);
    if (kind == .sound) {
        if (session.has_remote_sound.swap(true, .acq_rel)) return ignore(session, pad);
        const player = playerFor(pad);
        if (player) |bin| setMute(bin, session.is_held.load(.acquire));
        if (player == null or !play(session, pad, player.?)) {
            // The call goes on, as the user is still heard.
            session.speaker_failed.store(true, .release);
            ignore(session, pad);
        }
        return self.host.track_added.?(self.host.ctx, session.id, session.trackOf(remote_sound), c.ZRTC_TRACK_MICROPHONE, toC(""), false, toC(""));
    }
    // Older ones of GStreamer do not know it. Then the second video is the screen, and the app knows better
    // where the peer said what its streams are.
    var name: ?[*:0]u8 = null;
    core.g_object_get(pad, "msid", &name, @as(?*anyopaque, null));
    defer core.g_free(name);
    const stream: Text = if (name) |text| std.mem.span(text) else "";
    const is_screen = std.mem.eql(u8, stream, screen_stream_name);
    const slot: u8 = if (!is_screen and !session.has_remote_camera.swap(true, .acq_rel)) remote_slot else if (!session.has_remote_screen.swap(true, .acq_rel)) remote_screen_slot else return ignore(session, pad);
    const player = playerFor(pad) orelse return ignore(session, pad);
    connectScreen(player, &session.screens[slot]);
    self.host.track_added.?(self.host.ctx, session.id, session.trackOf(slot), if (slot == remote_slot) c.ZRTC_TRACK_CAMERA else c.ZRTC_TRACK_SCREEN, toC(""), false, toC(stream));
    if (!play(session, pad, player)) ignore(session, pad);
}

/// Null for a codec that was not offered.
fn kindOf(pad: *Object) ?enum { sound, picture } {
    const core = &self.gst.?.core;
    const caps = core.gst_pad_get_current_caps(pad) orelse return null;
    defer core.gst_mini_object_unref(caps);
    const structure = core.gst_caps_get_structure(caps, 0) orelse return null;
    const codec = std.mem.span(core.gst_structure_get_string(structure, "encoding-name") orelse return null);
    return if (std.ascii.eqlIgnoreCase(codec, "OPUS")) .sound else if (std.ascii.eqlIgnoreCase(codec, "VP8")) .picture else null;
}

/// Decodes what comes from `pad`, with elements that are named here, so the peer chooses none. Sound goes to
/// the element `speaker` through `volume`, and pictures to `screen`. Null if there is no way to.
pub fn playerFor(pad: *Object) ?*Object {
    const gst = &self.gst.?;
    const core = &gst.core;
    if ((kindOf(pad) orelse return null) == .sound) {
        const way = "rtpopusdepay ! opusdec plc=true use-inband-fec=true ! audioconvert ! audioresample ! volume name=volume ! queue ! ";
        self.speaker_lock.lockUncancelable(self.io);
        const wanted = self.selected[c.ZRTC_DEVICE_SPEAKER];
        self.speaker_lock.unlock(self.io);
        if (wanted.isTest()) return gst.parseBin(way ++ "fakesink name=speaker sync=true async=false");
        const uses_pulse = self.uses_pulse.load(.acquire);
        const bin = gst.parseBin(if (uses_pulse) way ++ "pulsesink name=speaker client-name=Zatrix" else way ++ "alsasink name=speaker") orelse return null;
        var buffer: [max_id + 8]u8 = undefined;
        if (wanted.get().len > 0) gst.setText(bin, "speaker", "device", soundName(&buffer, &wanted, uses_pulse));
        return bin;
    }
    const caps = core.gst_pad_get_current_caps(pad) orelse return null;
    defer core.gst_mini_object_unref(caps);
    const structure = core.gst_caps_get_structure(caps, 0) orelse return null;
    // Says what is received. WebRTC asks for it when it makes a later offer of a part that only receives, and
    // cannot make one without the number.
    var payload: c_int = default_video_payload;
    _ = core.gst_structure_get_int(structure, "payload", &payload);
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("capsfilter caps=\"application/x-rtp,media=video,encoding-name=VP8,clock-rate=90000,payload={d}", .{payload}) catch unreachable;
    for ([_][:0]const u8{ "rtcp-fb-nack", "rtcp-fb-nack-pli", "rtcp-fb-ccm-fir" }) |field| if (core.gst_structure_has_field(structure, field) != 0) {
        writer.print(",{s}=(boolean)true", .{field}) catch unreachable;
    };
    writer.writeAll("\" ! rtpvp8depay request-keyframe=true ! vp8dec threads=2 ! queue leaky=downstream max-size-buffers=6 ! videoconvert ! videoscale ! " ++
        "video/x-raw,format=BGRA,width=[1,1920],height=[1,1080],pixel-aspect-ratio=1/1 ! fakesink name=screen sync=true async=false signal-handoffs=true\x00") catch unreachable;
    return gst.parseBin(writer.buffered()[0 .. writer.end - 1 :0]);
}

/// Of a player. One of pictures has no volume.
pub fn setMute(player: *Object, is_muted: bool) void {
    const gst = &self.gst.?;
    const volume = gst.core.gst_bin_get_by_name(player, "volume") orelse return;
    defer gst.core.gst_object_unref(volume);
    gst.setNumber(volume, "mute", @intFromBool(is_muted));
}

/// Takes `bin`. False if it does not start.
pub fn play(session: *Session, pad: *Object, bin: *Object) bool {
    const core = &self.gst.?.core;
    _ = core.gst_bin_add(session.pipeline, bin);
    if (core.gst_element_set_state(bin, GStreamer.state.ready) != 0) {
        if (core.gst_element_get_static_pad(bin, "sink")) |sink| {
            defer core.gst_object_unref(sink);
            if (core.gst_element_sync_state_with_parent(bin) != 0 and core.gst_pad_link(pad, sink) == 0) return true;
        }
    }
    _ = core.gst_element_set_state(bin, GStreamer.state.none);
    _ = core.gst_bin_remove(session.pipeline, bin);
    return false;
}

/// A pad without a way would end the whole connection.
pub fn ignore(session: *Session, pad: *Object) void {
    const sink = self.gst.?.core.gst_element_factory_make("fakesink", null) orelse return;
    self.gst.?.setNumber(sink, "async", 0);
    self.gst.?.setNumber(sink, "sync", 0);
    _ = play(session, pad, sink);
}

/// Ends a player that another one replaced. No lock may be held that its threads take.
pub fn retire(session: *Session, player: *Object) void {
    const core = &self.gst.?.core;
    if (core.gst_element_get_static_pad(player, "sink")) |sink| {
        defer core.gst_object_unref(sink);
        if (core.gst_pad_get_peer(sink)) |pad| {
            defer core.gst_object_unref(pad);
            _ = core.gst_pad_unlink(pad, sink);
            ignore(session, pad);
        }
    }
    _ = core.gst_element_set_state(player, GStreamer.state.none);
    _ = core.gst_bin_remove(session.pipeline, player);
}

fn connectScreen(bin: *Object, screen: *Screen) void {
    const core = &self.gst.?.core;
    const sink = core.gst_bin_get_by_name(bin, "screen") orelse return;
    defer core.gst_object_unref(sink);
    _ = core.g_signal_connect_data(sink, "handoff", &pictureCame, screen, null, 0);
}

fn pictureCame(_: *Object, buffer: *Object, pad: *Object, screen: *const Screen) callconv(.c) void {
    if (!screen.session.is_held.load(.acquire)) showPicture(screen.session.id, screen.track, buffer, pad);
}

pub fn showPicture(session: u64, track: u64, buffer: *Object, pad: *Object) void {
    const core = &self.gst.?.core;
    const caps = core.gst_pad_get_current_caps(pad) orelse return;
    defer core.gst_mini_object_unref(caps);
    const structure = core.gst_caps_get_structure(caps, 0) orelse return;
    var width: c_int = 0;
    var height: c_int = 0;
    if (core.gst_structure_get_int(structure, "width", &width) == 0 or core.gst_structure_get_int(structure, "height", &height) == 0) return;
    if (width <= 0 or height <= 0 or width > 4096 or height > 4096) return;
    const stride = @as(usize, @intCast(width)) * 4;
    const size = stride * @as(usize, @intCast(height));
    if (core.gst_buffer_get_size(buffer) != size) return;
    const pixels = self.host.reserve_frame.?(self.host.ctx, track, @intCast(width), @intCast(height), @intCast(stride));
    if (pixels == null) return;
    _ = core.gst_buffer_extract(buffer, 0, pixels, size);
    self.host.commit_frame.?(self.host.ctx, session, track);
}

// Errors, which come from threads that cannot stop themselves

fn watch() void {
    while (!self.is_ending.load(.acquire)) {
        // ponytail: ten looks a second, and only in a helper that had a call or a preview.
        self.io.sleep(.fromMilliseconds(watch_ms), .awake) catch {};
        // `destroy` waits for this thread, not for the lock.
        lock();
        defer unlock();
        if (self.session) |session| lookAt(session);
    }
}

fn lookAt(session: *Session) void {
    const core = &self.gst.?.core;
    followShare(session);
    if (session.sfu) |sfu| if (!session.is_over) sfu.tick();
    if (session.speaker_failed.swap(false, .acq_rel)) self.host.device_lost.?(self.host.ctx, c.ZRTC_DEVICE_SPEAKER, toC(self.selected[c.ZRTC_DEVICE_SPEAKER].get()));
    while (core.gst_bus_pop_filtered(session.bus, GStreamer.message_error | GStreamer.message_latency)) |message| {
        defer core.gst_mini_object_unref(message);
        if (message.type == GStreamer.message_latency) {
            _ = core.gst_bin_recalculate_latency(session.pipeline);
        } else if (isFrom(message, session.camera.source)) {
            cameraFailed(session);
        } else if (isFrom(message, session.screen.source)) {
            refuseShare(session);
        } else if (isFrom(message, session.microphone.source)) {
            stopSource(session, &session.microphone);
            refuse(session, c.ZRTC_TRACK_MICROPHONE);
        } else if (session.webrtc != null and isInside(message, session)) fail(session, c.ZRTC_FAILURE_MEDIA);
    }
}

fn isFrom(message: *const GStreamer.Message, bin: ?*Object) bool {
    return self.gst.?.core.gst_object_has_as_ancestor(message.source, bin orelse return false) != 0;
}

/// Not of something that was taken out meanwhile.
fn isInside(message: *const GStreamer.Message, session: *Session) bool {
    return isFrom(message, session.pipeline);
}

/// It was pulled out, or another program has it.
fn cameraFailed(session: *Session) void {
    stopCamera(session);
    const wanted = self.selected[c.ZRTC_DEVICE_CAMERA].get();
    var cameras: Cameras = .{};
    const is_there = while (cameras.next(self.io)) |camera| {
        if (wanted.len == 0 or std.mem.eql(u8, camera.id(), wanted)) break true;
    } else false;
    if (is_there or self.selected[c.ZRTC_DEVICE_CAMERA].isTest()) return refuse(session, c.ZRTC_TRACK_CAMERA);
    // Another one may take its place, which the app then selects.
    self.host.device_lost.?(self.host.ctx, c.ZRTC_DEVICE_CAMERA, toC(wanted));
    listDevices();
}

test {
    _ = ScreenPortal;
}

test "speech fills most of the level, and noise little of it" {
    try std.testing.expectEqual(0, levelOf(0));
    try std.testing.expectEqual(0, levelOf(std.math.nan(f32)));
    try std.testing.expectEqual(100, levelOf(1));
    try std.testing.expect(levelOf(0.005) < 25 and levelOf(0.2) > 70);
}
