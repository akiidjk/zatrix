//! Decodes AAC in MP4 files with the GStreamer of the system, in the helper of `SoundHelper.zig` only.
//!
//! `load` runs before the sandbox closes and `open` after it. There is no pipeline and no thread: this
//! file hands the clip to a demuxer in pieces, and the sound comes back within the same call. It names
//! each plugin and element, so a clip chooses none of them.
const std = @import("std");
const builtin = @import("builtin");
const SystemSound = @This();
const Text = []const u8;
const helper = @import("SoundHelper.zig");
const Frame = helper.Frame;
const gpa = std.heap.c_allocator;

const Element = opaque {};
const Pad = opaque {};
const PadTemplate = opaque {};
const Caps = opaque {};
const Structure = opaque {};
const Plugin = opaque {};
/// The parts of these that GStreamer 1 promises to keep.
const Event = extern struct { object: [64]u8 align(8), type: c_int };
const Query = extern struct { object: [64]u8 align(8), type: c_int };
const Buffer = extern struct { object: [64]u8 align(8), pool: ?*anyopaque, pts: u64, dts: u64, duration: u64, offset: u64, offset_end: u64 };
const Segment = extern struct {
    flags: c_uint,
    rate: f64,
    applied_rate: f64,
    format: c_int,
    base: u64,
    offset: u64,
    start: u64,
    stop: u64,
    time: u64,
    position: u64,
    duration: u64,
    reserved: [4]?*anyopaque,
};
const ProbeInfo = extern struct { type: c_uint, id: c_ulong, data: ?*Buffer, offset: u64, size: c_uint };

const none = std.math.maxInt(u64);
const event_seek = 51201;
const event_segment = 17934;
const query_duration = 5123;
const query_seeking = 15363;
const query_scheduling = 38401;
const format_bytes = 2;
const format_time = 3;
const flow_ok = 0;
const flow_eos = -3;
const flow_error = -5;
const state_ready = 2;
const state_playing = 4;

/// Of libgstreamer, and of the GObject and GLib that it brings.
const Api = struct {
    gst_init_check: *const fn (?*c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    gst_plugin_load_file: *const fn ([*:0]const u8, ?*anyopaque) callconv(.c) ?*Plugin,
    gst_element_factory_make: *const fn ([*:0]const u8, ?[*:0]const u8) callconv(.c) ?*Element,
    gst_element_get_static_pad: *const fn (*Element, [*:0]const u8) callconv(.c) ?*Pad,
    gst_element_set_state: *const fn (*Element, c_int) callconv(.c) c_int,
    gst_pad_new: *const fn ([*:0]const u8, c_int) callconv(.c) ?*Pad,
    gst_pad_new_from_template: *const fn (*PadTemplate, [*:0]const u8) callconv(.c) ?*Pad,
    gst_pad_template_new: *const fn ([*:0]const u8, c_int, c_int, *Caps) callconv(.c) ?*PadTemplate,
    gst_pad_set_active: *const fn (*Pad, c_int) callconv(.c) c_int,
    gst_pad_set_event_function_full: *const fn (*Pad, *const fn (*Pad, ?*anyopaque, *Event) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) void,
    gst_pad_set_query_function_full: *const fn (*Pad, *const fn (*Pad, ?*anyopaque, *Query) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) void,
    gst_pad_set_chain_function_full: *const fn (*Pad, *const fn (*Pad, ?*anyopaque, *Buffer) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) void,
    gst_pad_add_probe: *const fn (*Pad, c_uint, *const fn (*Pad, *ProbeInfo, ?*anyopaque) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_ulong,
    gst_pad_link: *const fn (*Pad, *Pad) callconv(.c) c_int,
    gst_pad_push: *const fn (*Pad, *Buffer) callconv(.c) c_int,
    gst_pad_push_event: *const fn (*Pad, *Event) callconv(.c) c_int,
    gst_pad_event_default: *const fn (*Pad, ?*anyopaque, *Event) callconv(.c) c_int,
    gst_pad_query_default: *const fn (*Pad, ?*anyopaque, *Query) callconv(.c) c_int,
    gst_pad_query_duration: *const fn (*Pad, c_int, *i64) callconv(.c) c_int,
    gst_pad_get_current_caps: *const fn (*Pad) callconv(.c) ?*Caps,
    gst_caps_from_string: *const fn ([*:0]const u8) callconv(.c) ?*Caps,
    gst_caps_get_structure: *const fn (*Caps, c_uint) callconv(.c) ?*Structure,
    gst_structure_has_name: *const fn (*Structure, [*:0]const u8) callconv(.c) c_int,
    gst_structure_get_int: *const fn (*Structure, [*:0]const u8, *c_int) callconv(.c) c_int,
    gst_event_new_stream_start: *const fn ([*:0]const u8) callconv(.c) *Event,
    gst_event_new_caps: *const fn (*Caps) callconv(.c) *Event,
    gst_event_new_segment: *const fn (*const Segment) callconv(.c) *Event,
    gst_event_new_flush_start: *const fn () callconv(.c) *Event,
    gst_event_new_flush_stop: *const fn (c_int) callconv(.c) *Event,
    gst_event_new_eos: *const fn () callconv(.c) *Event,
    gst_event_new_seek: *const fn (f64, c_int, c_int, c_int, i64, c_int, i64) callconv(.c) *Event,
    gst_event_parse_seek: *const fn (*Event, ?*f64, *c_int, ?*c_int, ?*c_int, *i64, ?*c_int, ?*i64) callconv(.c) void,
    gst_event_parse_segment: *const fn (*Event, *?*const Segment) callconv(.c) void,
    gst_event_get_seqnum: *const fn (*Event) callconv(.c) u32,
    gst_event_set_seqnum: *const fn (*Event, u32) callconv(.c) void,
    gst_query_parse_duration: *const fn (*Query, *c_int, ?*i64) callconv(.c) void,
    gst_query_set_duration: *const fn (*Query, c_int, i64) callconv(.c) void,
    gst_query_parse_seeking: *const fn (*Query, *c_int, ?*c_int, ?*i64, ?*i64) callconv(.c) void,
    gst_query_set_seeking: *const fn (*Query, c_int, c_int, i64, i64) callconv(.c) void,
    gst_query_set_scheduling: *const fn (*Query, c_int, c_int, c_int, c_int) callconv(.c) void,
    gst_query_add_scheduling_mode: *const fn (*Query, c_int) callconv(.c) void,
    gst_segment_init: *const fn (*Segment, c_int) callconv(.c) void,
    gst_buffer_new_wrapped_full: *const fn (c_int, [*]const u8, usize, usize, usize, ?*anyopaque, ?*anyopaque) callconv(.c) *Buffer,
    gst_buffer_get_size: *const fn (*Buffer) callconv(.c) usize,
    gst_buffer_extract: *const fn (*Buffer, usize, [*]u8, usize) callconv(.c) usize,
    gst_mini_object_unref: *const fn (*anyopaque) callconv(.c) void,
    g_time_zone_new_local: *const fn () callconv(.c) ?*anyopaque,
    g_signal_connect_data: *const fn (*Element, [*:0]const u8, *const fn (*Element, *Pad, ?*anyopaque) callconv(.c) void, ?*anyopaque, ?*anyopaque, c_int) callconv(.c) c_ulong,
    g_log_set_writer_func: *const fn (*const fn (c_int, ?*const anyopaque, usize, ?*anyopaque) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) void,
};

const library = "libgstreamer-1.0.so.0";
/// What a piece of the clip may decode to has to fit into `pending`.
const piece = 4096;
const max_pending = 1 << 21;
/// AAC needs the packets before the one it decodes.
const lead_ns = 100 * std.time.ns_per_ms;

/// There is one clip in a helper, and most callbacks have no other way to it.
var self: SystemSound = undefined;

api: Api,
source: *Pad,
sink: *Pad,
demuxer: *Element,
decoder: *Pad,
bytes: Text = "",
/// The next byte for the demuxer.
at: usize = 0,
/// The demuxer went to another place while it had a piece.
jumped: bool = false,
/// Nothing of the clip is left.
finished: bool = false,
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

/// Null if the system has no GStreamer that decodes AAC. For the start of the helper.
pub fn load() ?*SystemSound {
    if (builtin.os.tag != .linux) return null;
    var lib = std.DynLib.open(library) catch return null;
    var api: Api = undefined;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        @field(api, name) = lib.lookup(@FieldType(Api, name), name) orelse return null;
    }
    // No list of plugins is read, made or written, and no code is made at run time.
    for ([_][2][*:0]const u8{ .{ "GST_REGISTRY_DISABLE", "yes" }, .{ "GST_REGISTRY_FORK", "no" }, .{ "ORC_CODE", "backup" }, .{ "TZ", "UTC" } }) |variable| {
        if (setenv(variable[0], variable[1], 1) != 0) return null;
    }
    // Messages can quote the clip, and the sandbox has no place for them.
    api.g_log_set_writer_func(discard, null, null);
    if (api.gst_init_check(null, null, null) == 0) return null;
    // GLib keeps it. The demuxer wants it for the date of a recording, and could not look it up later.
    _ = api.g_time_zone_new_local();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = folderOf(@ptrCast(api.gst_init_check), &buffer) orelse return null;
    for ([_]Text{ "isomp4", "audioconvert", "audioresample" }) |name| if (!loadPlugin(api, folder, name)) return null;
    const demuxer = api.gst_element_factory_make("qtdemux", null) orelse return null;
    const decoder = for ([_]struct { Text, [*:0]const u8 }{ .{ "libav", "avdec_aac" }, .{ "fdkaac", "fdkaacdec" }, .{ "faad", "faad" } }) |known| {
        if (loadPlugin(api, folder, known[0])) if (api.gst_element_factory_make(known[1], null)) |made| break made;
    } else return null;
    const convert = api.gst_element_factory_make("audioconvert", null) orelse return null;
    const resample = api.gst_element_factory_make("audioresample", null) orelse return null;
    const caps = api.gst_caps_from_string(std.fmt.comptimePrint("audio/x-raw,format=F32LE,rate={d},channels=2,layout=interleaved", .{helper.rate})) orelse return null;
    const always = 0;
    const template = api.gst_pad_template_new("sink", 2, always, caps) orelse return null;
    self = .{
        .api = api,
        .source = api.gst_pad_new("src", 1) orelse return null,
        .sink = api.gst_pad_new_from_template(template, "sink") orelse return null,
        .demuxer = demuxer,
        .decoder = api.gst_element_get_static_pad(decoder, "sink") orelse return null,
    };
    api.gst_segment_init(&self.segment, format_time);
    api.gst_pad_set_event_function_full(self.source, sourceEvent, null, null);
    api.gst_pad_set_query_function_full(self.source, sourceQuery, null, null);
    api.gst_pad_set_event_function_full(self.sink, sinkEvent, null, null);
    api.gst_pad_set_chain_function_full(self.sink, sinkChain, null, null);
    for ([_][2]?*Pad{
        .{ api.gst_element_get_static_pad(decoder, "src"), api.gst_element_get_static_pad(convert, "sink") },
        .{ api.gst_element_get_static_pad(convert, "src"), api.gst_element_get_static_pad(resample, "sink") },
        .{ api.gst_element_get_static_pad(resample, "src"), self.sink },
        .{ self.source, api.gst_element_get_static_pad(demuxer, "sink") },
    }) |ends| if (api.gst_pad_link(ends[0] orelse return null, ends[1] orelse return null) != 0) return null;
    for ([_]*Pad{ self.sink, self.source }) |pad| if (api.gst_pad_set_active(pad, 1) == 0) return null;
    _ = api.g_signal_connect_data(demuxer, "pad-added", padAdded, null, null, 0);
    for ([_]*Element{ resample, convert, decoder, demuxer }) |element| if (api.gst_element_set_state(element, state_playing) == 0) return null;
    return &self;
}

/// `bytes` have to stay as long as the helper.
pub fn open(system: *SystemSound, bytes: Text) error{Unsupported}!*SystemSound {
    system.bytes = bytes;
    system.begin();
    while (system.pending.items.len == 0) if (!system.feed()) return error.Unsupported;
    var ns: i64 = 0;
    if (system.track) |track| if (system.api.gst_pad_query_duration(track, format_time, &ns) != 0 and ns > 0) {
        system.length_frames = framesOf(ns);
    };
    // A file of fragments tells only the length of what was read.
    if (std.mem.find(u8, bytes, "moof") != null) {
        system.skip_ns = std.math.maxInt(i64);
        system.restart();
        while (system.feed()) {}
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
        if (!system.feed()) return 0;
    }
    const rest = system.pending.items[system.taken..];
    const n = @min(rest.len, out.len);
    @memcpy(out[0..n], rest[0..n]);
    system.taken += n;
    return n;
}

pub fn seek(system: *SystemSound, frame: u64) void {
    const api = system.api;
    // Far beyond the longest clip.
    system.skip_ns = @intCast(@as(u64, @min(frame, 1 << 40)) * std.time.ns_per_ms / (helper.rate / 1000));
    system.forget();
    system.jumped = false;
    system.drop_packets = false;
    // Near the beginning there is no packet to lead with but the ones a seek leaves out.
    if (system.skip_ns > lead_ns) {
        const flush_accurate = 1 | 2;
        const event = api.gst_event_new_seek(1, format_time, flush_accurate, 1, system.skip_ns - lead_ns, 0, -1);
        if (api.gst_pad_push_event(system.sink, event) != 0 and system.jumped) {
            system.jumped = false;
            return;
        }
    }
    // A file of fragments has no index to seek with either.
    system.restart();
}

/// Lets the packets pass by from the beginning, up to the time that is to hear.
fn restart(system: *SystemSound) void {
    const api = system.api;
    system.flush(0);
    _ = api.gst_element_set_state(system.demuxer, state_ready);
    system.track = null;
    system.drop_packets = true;
    _ = api.gst_element_set_state(system.demuxer, state_playing);
    system.begin();
}

fn forget(system: *SystemSound) void {
    std.crypto.secureZero(Frame, system.pending.items);
    system.pending.clearRetainingCapacity();
    system.taken = 0;
}

fn begin(system: *SystemSound) void {
    const api = system.api;
    system.at = 0;
    system.finished = false;
    system.jumped = false;
    _ = api.gst_pad_push_event(system.source, api.gst_event_new_stream_start("clip"));
    if (api.gst_caps_from_string("video/quicktime")) |caps| {
        _ = api.gst_pad_push_event(system.source, api.gst_event_new_caps(caps));
        api.gst_mini_object_unref(caps);
    }
    system.pushSegment(null);
}

/// Gives the demuxer the next piece. False if nothing more can come.
fn feed(system: *SystemSound) bool {
    const api = system.api;
    if (system.finished) return false;
    if (system.at >= system.bytes.len) {
        system.finished = true;
        _ = api.gst_pad_push_event(system.source, api.gst_event_new_eos());
        return true;
    }
    const n = @min(piece, system.bytes.len - system.at);
    const read_only = 2;
    const buffer = api.gst_buffer_new_wrapped_full(read_only, system.bytes[system.at..].ptr, n, 0, n, null, null);
    buffer.offset = system.at;
    system.at += n;
    const result = api.gst_pad_push(system.source, buffer);
    if (system.jumped) {
        system.jumped = false;
        return true;
    }
    if (result == flow_eos) system.at = system.bytes.len;
    // What was decoded before an error still plays.
    if (result != flow_ok and result != flow_eos) system.finished = true;
    return true;
}

fn pushSegment(system: *SystemSound, seqnum: ?u32) void {
    const api = system.api;
    var segment: Segment = undefined;
    api.gst_segment_init(&segment, format_bytes);
    segment.start = system.at;
    segment.time = system.at;
    segment.position = system.at;
    segment.stop = system.bytes.len;
    const event = api.gst_event_new_segment(&segment);
    if (seqnum) |number| api.gst_event_set_seqnum(event, number);
    _ = api.gst_pad_push_event(system.source, event);
}

/// Drops what the elements hold.
fn flush(system: *SystemSound, seqnum: u32) void {
    const api = system.api;
    for ([_]*Event{ api.gst_event_new_flush_start(), api.gst_event_new_flush_stop(1) }) |event| {
        if (seqnum != 0) api.gst_event_set_seqnum(event, seqnum);
        _ = api.gst_pad_push_event(system.source, event);
    }
}

/// The demuxer wants another part of the file, and expects it to start within this call.
fn sourceEvent(pad: *Pad, parent: ?*anyopaque, event: *Event) callconv(.c) c_int {
    const api = self.api;
    if (event.type != event_seek) return api.gst_pad_event_default(pad, parent, event);
    var format: c_int = 0;
    var start: i64 = 0;
    api.gst_event_parse_seek(event, null, &format, null, null, &start, null, null);
    const seqnum = api.gst_event_get_seqnum(event);
    api.gst_mini_object_unref(event);
    if (format != format_bytes or start < 0 or start > self.bytes.len) return 0;
    self.at = @intCast(start);
    self.finished = false;
    self.jumped = true;
    self.flush(seqnum);
    self.pushSegment(seqnum);
    return 1;
}

fn sourceQuery(pad: *Pad, parent: ?*anyopaque, query: *Query) callconv(.c) c_int {
    const api = self.api;
    var format: c_int = 0;
    switch (query.type) {
        query_seeking => {
            api.gst_query_parse_seeking(query, &format, null, null, null);
            if (format != format_bytes) return 0;
            api.gst_query_set_seeking(query, format, 1, 0, @intCast(self.bytes.len));
        },
        query_duration => {
            api.gst_query_parse_duration(query, &format, null);
            if (format != format_bytes) return 0;
            api.gst_query_set_duration(query, format, @intCast(self.bytes.len));
        },
        // Only pushing. A demuxer that pulls starts a thread.
        query_scheduling => {
            const seekable = 1;
            const push = 1;
            api.gst_query_set_scheduling(query, seekable, 1, -1, 0);
            api.gst_query_add_scheduling_mode(query, push);
        },
        else => return api.gst_pad_query_default(pad, parent, query),
    }
    return 1;
}

/// Plays the first AAC track.
fn padAdded(_: *Element, pad: *Pad, _: ?*anyopaque) callconv(.c) void {
    const api = self.api;
    if (self.track != null) return;
    const caps = api.gst_pad_get_current_caps(pad) orelse return;
    defer api.gst_mini_object_unref(caps);
    const format = api.gst_caps_get_structure(caps, 0) orelse return;
    var version: c_int = 0;
    if (api.gst_structure_has_name(format, "audio/mpeg") == 0) return;
    if (api.gst_structure_get_int(format, "mpegversion", &version) == 0 or version != 4) return;
    if (api.gst_pad_link(pad, self.decoder) != 0) return;
    self.track = pad;
    const buffers = 1 << 4;
    _ = api.gst_pad_add_probe(pad, buffers, filterPacket, null, null);
}

fn filterPacket(_: *Pad, info: *ProbeInfo, _: ?*anyopaque) callconv(.c) c_int {
    const drop = 0;
    const pass = 1;
    const packet = info.data orelse return pass;
    if (packet.pts != none and packet.duration != none) self.last_ns = @max(self.last_ns, packet.pts +| packet.duration);
    // The times of packets can be off by the silence at the beginning, never by a second.
    const early = @as(i128, self.skip_ns) - std.time.ns_per_s;
    return if (self.drop_packets and packet.pts != none and packet.pts < early) drop else pass;
}

fn sinkEvent(pad: *Pad, parent: ?*anyopaque, event: *Event) callconv(.c) c_int {
    if (event.type == event_segment) {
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

fn discard(_: c_int, _: ?*const anyopaque, _: usize, _: ?*anyopaque) callconv(.c) c_int {
    const handled = 1;
    return handled;
}

fn loadPlugin(api: Api, folder: Text, name: Text) bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buffer, "{s}/libgst{s}.so", .{ folder, name }, 0) catch return false;
    return api.gst_plugin_load_file(path, null) != null;
}

/// Where the plugins of the GStreamer of the system are, which is beside its library.
pub fn pluginFolder(buffer: *[std.Io.Dir.max_path_bytes]u8) ?Text {
    var lib = std.DynLib.open(library) catch return null;
    defer lib.close();
    return folderOf(lib.lookup(*const anyopaque, "gst_init_check") orelse return null, buffer);
}

fn folderOf(symbol: *const anyopaque, buffer: []u8) ?Text {
    var info: SymbolInfo = undefined;
    if (dladdr(symbol, &info) == 0) return null;
    const lib = std.fs.path.dirname(std.mem.span(info.file orelse return null)) orelse return null;
    return std.fmt.bufPrint(buffer, "{s}/gstreamer-1.0", .{lib}) catch null;
}

const SymbolInfo = extern struct { file: ?[*:0]const u8, base: ?*anyopaque, name: ?[*:0]const u8, address: ?*anyopaque };
extern "c" fn dladdr(symbol: *const anyopaque, info: *SymbolInfo) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
