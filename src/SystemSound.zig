//! Decodes AAC in MP4 files and Opus in WebM with the GStreamer of the system, in the helper of
//! `SoundHelper.zig` only. `SystemClip.zig` says how.
const std = @import("std");
const SystemClip = @import("SystemClip.zig");
const SystemSound = @This();
const Text = []const u8;
const helper = @import("SoundHelper.zig");
const Frame = helper.Frame;
const Api = SystemClip.Api;
const Element = SystemClip.Element;
const Pad = SystemClip.Pad;
const Event = SystemClip.Event;
const Buffer = SystemClip.Buffer;
const Segment = SystemClip.Segment;
const none = SystemClip.none;
const format_time = SystemClip.format_time;
const flow_ok = SystemClip.flow_ok;
const flow_error = SystemClip.flow_error;
const gpa = std.heap.c_allocator;

const max_pending = 1 << 21;
/// AAC and Opus need the packets before the one they decode.
const lead_ns = 100 * std.time.ns_per_ms;

var self: SystemSound = undefined;

api: Api,
clip: *SystemClip,
sink: *Pad,
convert: *Pad,
/// Null for what the system cannot decode.
aac: ?*Element,
opus: ?*Element,
track: ?*Pad = null,
length_frames: u64 = 0,
segment: Segment = undefined,
/// Sound before this time is not to hear.
skip_ns: i64 = 0,
/// Packets long before `skip_ns` need no decoding.
drop_packets: bool = false,
/// Where the last packet ends.
last_ns: u64 = 0,
pending: std.ArrayList(Frame) = .empty,
taken: usize = 0,

/// Null if the system has no GStreamer that decodes sound. For the start of the helper.
pub fn load() ?*SystemSound {
    const clip = SystemClip.load(padAdded) orelse return null;
    const api = clip.api;
    const aac = for ([_]struct { Text, [*:0]const u8 }{ .{ "libav", "avdec_aac" }, .{ "fdkaac", "fdkaacdec" }, .{ "faad", "faad" } }) |known| {
        if (clip.make(known[0], known[1])) |made| break made;
    } else null;
    const opus = clip.make("opus", "opusdec");
    if (aac == null and opus == null) return null;
    const convert = clip.make("audioconvert", "audioconvert") orelse return null;
    const resample = clip.make("audioresample", "audioresample") orelse return null;
    const caps = std.fmt.comptimePrint("audio/x-raw,format=F32LE,rate={d},channels=2,layout=interleaved", .{helper.rate});
    self = .{
        .api = api,
        .clip = clip,
        .sink = clip.makeSink(caps, sinkEvent, sinkChain) orelse return null,
        .convert = api.gst_element_get_static_pad(convert, "sink") orelse return null,
        .aac = aac,
        .opus = opus,
    };
    api.gst_segment_init(&self.segment, format_time);
    for ([_][2]?*Pad{
        .{ api.gst_element_get_static_pad(convert, "src"), api.gst_element_get_static_pad(resample, "sink") },
        .{ api.gst_element_get_static_pad(resample, "src"), self.sink },
    }) |ends| if (api.gst_pad_link(ends[0] orelse return null, ends[1] orelse return null) != 0) return null;
    for ([_]?*Element{ resample, convert, aac, opus }) |element| {
        if (element) |known| if (api.gst_element_set_state(known, SystemClip.state_playing) == 0) return null;
    }
    return &self;
}

/// `bytes` have to stay as long as the helper.
pub fn open(system: *SystemSound, bytes: Text) error{Unsupported}!*SystemSound {
    try system.clip.open(bytes);
    while (system.pending.items.len == 0) if (!system.clip.feed()) return error.Unsupported;
    var ns: i64 = 0;
    if (system.track) |track| if (system.api.gst_pad_query_duration(track, format_time, &ns) != 0 and ns > 0) {
        system.length_frames = framesOf(ns);
    };
    if (system.clip.isFragmented()) {
        system.skip_ns = std.math.maxInt(i64);
        system.restart();
        while (system.clip.feed()) {}
        system.length_frames = framesOf(system.last_ns);
        system.seek(0);
    }
    return system;
}

pub fn close(system: *SystemSound) void {
    system.forget();
}

/// 0 if the file does not say.
pub fn length(system: *const SystemSound) u64 {
    return system.length_frames;
}

/// Returns 0 at the end.
pub fn read(system: *SystemSound, out: []Frame) usize {
    while (system.taken == system.pending.items.len) {
        system.forget();
        if (!system.clip.feed()) return 0;
    }
    const rest = system.pending.items[system.taken..];
    const n = @min(rest.len, out.len);
    @memcpy(out[0..n], rest[0..n]);
    system.taken += n;
    return n;
}

pub fn seek(system: *SystemSound, frame: u64) void {
    // Far beyond the longest clip.
    system.skip_ns = @intCast(@as(u64, @min(frame, 1 << 40)) * std.time.ns_per_ms / (helper.rate / 1000));
    system.forget();
    system.drop_packets = false;
    // Near the beginning there is no packet to lead with but the ones a seek leaves out.
    if (system.skip_ns > lead_ns and system.clip.seek(system.sink, system.skip_ns - lead_ns)) return;
    system.restart();
}

/// Lets the packets pass by from the beginning, up to the time that is to hear.
fn restart(system: *SystemSound) void {
    system.track = null;
    system.drop_packets = true;
    system.clip.restart();
}

fn forget(system: *SystemSound) void {
    std.crypto.secureZero(Frame, system.pending.items);
    system.pending.clearRetainingCapacity();
    system.taken = 0;
}

/// Plays the first track that the system can decode.
fn padAdded(_: *Element, pad: *Pad, _: ?*anyopaque) callconv(.c) void {
    const api = self.api;
    if (self.track != null) return;
    const caps = api.gst_pad_get_current_caps(pad) orelse return;
    defer api.gst_mini_object_unref(caps);
    const format = api.gst_caps_get_structure(caps, 0) orelse return;
    var version: c_int = 0;
    const is_aac = api.gst_structure_has_name(format, "audio/mpeg") != 0 and api.gst_structure_get_int(format, "mpegversion", &version) != 0 and version == 4;
    const is_opus = api.gst_structure_has_name(format, "audio/x-opus") != 0;
    const decoder = (if (is_aac) self.aac else if (is_opus) self.opus else null) orelse return;
    const sink = api.gst_element_get_static_pad(decoder, "sink") orelse return;
    // After a restart it still is.
    _ = api.gst_pad_link(api.gst_element_get_static_pad(decoder, "src") orelse return, self.convert);
    if (api.gst_pad_link(pad, sink) != 0) return;
    self.track = pad;
    const buffers = 1 << 4;
    _ = api.gst_pad_add_probe(pad, buffers, filterPacket, null, null);
}

fn filterPacket(_: *Pad, info: *SystemClip.ProbeInfo, _: ?*anyopaque) callconv(.c) c_int {
    const drop = 0;
    const pass = 1;
    const packet: *Buffer = @ptrCast(@alignCast(info.data orelse return pass));
    if (packet.pts != none and packet.duration != none) self.last_ns = @max(self.last_ns, packet.pts +| packet.duration);
    // The times of packets can be off by the silence at the beginning, never by a second.
    const early = @as(i128, self.skip_ns) - std.time.ns_per_s;
    return if (self.drop_packets and packet.pts != none and packet.pts < early) drop else pass;
}

fn sinkEvent(pad: *Pad, parent: ?*anyopaque, event: *Event) callconv(.c) c_int {
    if (event.type == SystemClip.event_segment) {
        var segment: ?*const Segment = null;
        self.api.gst_event_parse_segment(event, &segment);
        if (segment) |now| if (now.format == format_time) {
            self.segment = now.*;
        };
    }
    return self.api.gst_pad_event_default(pad, parent, event);
}

fn sinkChain(_: *Pad, _: ?*anyopaque, buffer: *Buffer) callconv(.c) c_int {
    const api = self.api;
    defer api.gst_mini_object_unref(buffer);
    var from: usize = 0;
    var to = api.gst_buffer_get_size(buffer) / @sizeOf(Frame);
    if (buffer.pts != none) {
        const pts: i128 = buffer.pts;
        // The encoder puts silence first, which is before the segment.
        const hidden = @max(self.segment.start, @as(i128, self.skip_ns) - self.segment.time + self.segment.start) - pts;
        from = framesOf(hidden);
        if (self.segment.stop != none) to = @min(to, framesOf(self.segment.stop - pts));
    }
    if (from >= to) return flow_ok;
    const count = to - from;
    if (self.pending.items.len + count > max_pending) return flow_error;
    const frames = self.pending.addManyAsSlice(gpa, count) catch return flow_error;
    const out = std.mem.sliceAsBytes(frames);
    @memset(out[api.gst_buffer_extract(buffer, from * @sizeOf(Frame), out.ptr, out.len)..], 0);
    return flow_ok;
}

/// The nearest number of frames, and none for a time before 0.
fn framesOf(ns: i128) usize {
    return @intCast(@min(1 << 48, @divFloor(@max(0, ns) * (helper.rate / 1000) + std.time.ns_per_ms / 2, std.time.ns_per_ms)));
}
