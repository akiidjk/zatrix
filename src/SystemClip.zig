//! Hands a clip in memory to the demuxers of the GStreamer of the system, in a helper process only.
//!
//! `load` runs before the sandbox closes and `open` after it. There is no pipeline and no thread: the
//! clip goes to the demuxer in pieces, and what comes out of it arrives within the same call. Each
//! plugin and element has its name here or in `SystemSound.zig` and `SystemVideo.zig`, so a clip
//! chooses none of them.
const std = @import("std");
const builtin = @import("builtin");
const SystemClip = @This();
const Text = []const u8;

pub const Element = opaque {};
pub const Pad = opaque {};
pub const PadTemplate = opaque {};
pub const Caps = opaque {};
pub const Structure = opaque {};
pub const Plugin = opaque {};
pub const TagList = opaque {};
/// The parts of these that GStreamer 1 promises to keep.
pub const Event = extern struct { object: [64]u8 align(8), type: c_int };
pub const Query = extern struct { object: [64]u8 align(8), type: c_int };
pub const Buffer = extern struct { head: [16]u8 align(8), flags: c_uint, object: [44]u8, pool: ?*anyopaque, pts: u64, dts: u64, duration: u64, offset: u64, offset_end: u64 };
pub const Segment = extern struct {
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
pub const ProbeInfo = extern struct { type: c_uint, id: c_ulong, data: ?*anyopaque, offset: u64, size: c_uint };

pub const none = std.math.maxInt(u64);
pub const event_seek = 51201;
pub const event_segment = 17934;
pub const event_caps = 12814;
pub const event_tag = 20510;
pub const query_duration = 5123;
pub const query_seeking = 15363;
pub const query_scheduling = 38401;
pub const format_bytes = 2;
pub const format_time = 3;
pub const flow_ok = 0;
pub const flow_eos = -3;
pub const flow_error = -5;
pub const state_ready = 2;
pub const state_playing = 4;
pub const MapInfo = extern struct { memory: ?*anyopaque, flags: c_int, data: [*]const u8, size: usize, max_size: usize, user_data: [4]?*anyopaque, reserved: [4]?*anyopaque };

pub const EventFunction = fn (*Pad, ?*anyopaque, *Event) callconv(.c) c_int;
pub const ChainFunction = fn (*Pad, ?*anyopaque, *Buffer) callconv(.c) c_int;

/// Of libgstreamer, and of the GObject and GLib that it brings.
pub const Api = struct {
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
    gst_util_set_object_arg: *const fn (*Element, [*:0]const u8, [*:0]const u8) callconv(.c) void,
    gst_event_parse_caps: *const fn (*Event, *?*Caps) callconv(.c) void,
    gst_event_parse_tag: *const fn (*Event, *?*TagList) callconv(.c) void,
    gst_tag_list_peek_string_index: *const fn (*TagList, [*:0]const u8, c_uint, *?[*:0]const u8) callconv(.c) c_int,
    gst_structure_get_string: *const fn (*Structure, [*:0]const u8) callconv(.c) ?[*:0]const u8,
    gst_structure_get_fraction: *const fn (*Structure, [*:0]const u8, *c_int, *c_int) callconv(.c) c_int,
    gst_mini_object_ref: *const fn (*anyopaque) callconv(.c) *anyopaque,
    gst_buffer_map: *const fn (*Buffer, *MapInfo, c_int) callconv(.c) c_int,
    gst_buffer_unmap: *const fn (*Buffer, *MapInfo) callconv(.c) void,
    g_time_zone_new_local: *const fn () callconv(.c) ?*anyopaque,
    g_signal_connect_data: *const fn (*Element, [*:0]const u8, *const fn (*Element, *Pad, ?*anyopaque) callconv(.c) void, ?*anyopaque, ?*anyopaque, c_int) callconv(.c) c_ulong,
    g_log_set_writer_func: *const fn (*const fn (c_int, ?*const anyopaque, usize, ?*anyopaque) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) void,
};

const library = "libgstreamer-1.0.so.0";
/// What this may decode to has to fit into the memory of the sound.
const piece = 4096;

/// There is one clip in a helper, and most callbacks have no other way to it.
var self: SystemClip = undefined;

pub const Container = enum {
    mp4,
    webm,

    /// Looks at the beginning only, and not at what the file calls itself.
    pub fn of(bytes: Text) ?Container {
        if (bytes.len >= 8 and std.mem.eql(u8, bytes[4..8], "ftyp")) return .mp4;
        return if (std.mem.startsWith(u8, bytes, "\x1a\x45\xdf\xa3")) .webm else null;
    }
};
pub const PadAdded = fn (*Element, *Pad, ?*anyopaque) callconv(.c) void;

api: Api,
folder: [:0]const u8,
source: *Pad,
demuxers: std.EnumArray(Container, ?*Element) = .initFill(null),
container: Container = .mp4,
bytes: Text = "",
/// The next byte for the demuxer.
at: usize = 0,
/// The demuxer went to another place while it had a piece.
jumped: bool = false,
/// Nothing of the clip is left.
finished: bool = false,

/// Null if the system has no GStreamer with a demuxer. `padAdded` gets each track.
pub fn load(padAdded: *const PadAdded) ?*SystemClip {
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
    const State = struct {
        var folder: [std.Io.Dir.max_path_bytes]u8 = undefined;
    };
    const folder = folderOf(@ptrCast(api.gst_init_check), &State.folder) orelse return null;
    self = .{ .api = api, .folder = folder, .source = api.gst_pad_new("src", 1) orelse return null };
    api.gst_pad_set_event_function_full(self.source, sourceEvent, null, null);
    api.gst_pad_set_query_function_full(self.source, sourceQuery, null, null);
    if (api.gst_pad_set_active(self.source, 1) == 0) return null;
    var any = false;
    for (std.enums.values(Container)) |container| {
        const known: struct { Text, [*:0]const u8 } = switch (container) {
            .mp4 => .{ "isomp4", "qtdemux" },
            .webm => .{ "matroska", "matroskademux" },
        };
        const demuxer = self.make(known[0], known[1]) orelse continue;
        _ = api.g_signal_connect_data(demuxer, "pad-added", padAdded, null, null, 0);
        if (api.gst_element_set_state(demuxer, state_playing) == 0) continue;
        self.demuxers.set(container, demuxer);
        any = true;
    }
    return if (any) &self else null;
}

/// An element of a plugin of the system. Before the sandbox closes.
pub fn make(clip: *SystemClip, plugin: Text, element: [*:0]const u8) ?*Element {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buffer, "{s}/libgst{s}.so", .{ clip.folder, plugin }, 0) catch return null;
    if (clip.api.gst_plugin_load_file(path, null) == null) return null;
    return clip.api.gst_element_factory_make(element, null);
}

/// The way out of the last element, or one between two of them. `ANY` takes all caps. A pad without
/// them would only take its first ones again.
pub fn makeSink(clip: *SystemClip, caps: [*:0]const u8, event: *const EventFunction, chain: *const ChainFunction) ?*Pad {
    const api = clip.api;
    const always = 0;
    const template = api.gst_pad_template_new("sink", 2, always, api.gst_caps_from_string(caps) orelse return null) orelse return null;
    const pad = api.gst_pad_new_from_template(template, "sink") orelse return null;
    api.gst_pad_set_event_function_full(pad, event, null, null);
    api.gst_pad_set_chain_function_full(pad, chain, null, null);
    return if (api.gst_pad_set_active(pad, 1) != 0) pad else null;
}

/// `bytes` have to stay as long as the helper.
pub fn open(clip: *SystemClip, bytes: Text) error{Unsupported}!void {
    clip.bytes = bytes;
    clip.container = Container.of(bytes) orelse return error.Unsupported;
    const demuxer = clip.demuxers.get(clip.container) orelse return error.Unsupported;
    const sink = clip.api.gst_element_get_static_pad(demuxer, "sink") orelse return error.Unsupported;
    if (clip.api.gst_pad_link(clip.source, sink) != 0) return error.Unsupported;
    clip.begin();
}

/// A file of fragments does not tell its length.
pub fn isFragmented(clip: *const SystemClip) bool {
    return clip.container == .mp4 and std.mem.find(u8, clip.bytes, "moof") != null;
}

/// Sends the demuxer of `track` to the last key frame before `ns`. False if the file has no index, as
/// one of fragments. Then only `restart` helps.
pub fn seek(clip: *SystemClip, track: *Pad, ns: i64) bool {
    clip.jumped = false;
    const flush_accurate = 1 | 2;
    const event = clip.api.gst_event_new_seek(1, format_time, flush_accurate, 1, ns, 0, -1);
    const sent = clip.api.gst_pad_push_event(track, event) != 0;
    defer clip.jumped = false;
    return sent and clip.jumped;
}

/// Begins the file again. The demuxer adds its tracks once more.
pub fn restart(clip: *SystemClip) void {
    const demuxer = clip.demuxers.get(clip.container).?;
    clip.flush(0);
    _ = clip.api.gst_element_set_state(demuxer, state_ready);
    _ = clip.api.gst_element_set_state(demuxer, state_playing);
    clip.begin();
}

fn begin(clip: *SystemClip) void {
    const api = clip.api;
    clip.at = 0;
    clip.finished = false;
    clip.jumped = false;
    _ = api.gst_pad_push_event(clip.source, api.gst_event_new_stream_start("clip"));
    if (api.gst_caps_from_string(if (clip.container == .mp4) "video/quicktime" else "video/x-matroska")) |caps| {
        _ = api.gst_pad_push_event(clip.source, api.gst_event_new_caps(caps));
        api.gst_mini_object_unref(caps);
    }
    clip.pushSegment(null);
}

/// Gives the demuxer the next piece. False if nothing more can come.
pub fn feed(clip: *SystemClip) bool {
    const api = clip.api;
    if (clip.finished) return false;
    if (clip.at >= clip.bytes.len) {
        clip.finished = true;
        _ = api.gst_pad_push_event(clip.source, api.gst_event_new_eos());
        return true;
    }
    const n = @min(piece, clip.bytes.len - clip.at);
    const read_only = 2;
    const buffer = api.gst_buffer_new_wrapped_full(read_only, clip.bytes[clip.at..].ptr, n, 0, n, null, null);
    buffer.offset = clip.at;
    clip.at += n;
    const result = api.gst_pad_push(clip.source, buffer);
    if (clip.jumped) {
        clip.jumped = false;
        return true;
    }
    if (result == flow_eos) clip.at = clip.bytes.len;
    // What was decoded before an error still plays.
    if (result != flow_ok and result != flow_eos) clip.finished = true;
    return true;
}

fn pushSegment(clip: *SystemClip, seqnum: ?u32) void {
    const api = clip.api;
    var segment: Segment = undefined;
    api.gst_segment_init(&segment, format_bytes);
    segment.start = clip.at;
    segment.time = clip.at;
    segment.position = clip.at;
    segment.stop = clip.bytes.len;
    const event = api.gst_event_new_segment(&segment);
    if (seqnum) |number| api.gst_event_set_seqnum(event, number);
    _ = api.gst_pad_push_event(clip.source, event);
}

/// Drops what the elements hold.
fn flush(clip: *SystemClip, seqnum: u32) void {
    const api = clip.api;
    for ([_]*Event{ api.gst_event_new_flush_start(), api.gst_event_new_flush_stop(1) }) |event| {
        if (seqnum != 0) api.gst_event_set_seqnum(event, seqnum);
        _ = api.gst_pad_push_event(clip.source, event);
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

fn discard(_: c_int, _: ?*const anyopaque, _: usize, _: ?*anyopaque) callconv(.c) c_int {
    const handled = 1;
    return handled;
}

/// Where the plugins of the GStreamer of the system are, which is beside its library.
pub fn pluginFolder(buffer: *[std.Io.Dir.max_path_bytes]u8) ?Text {
    var lib = std.DynLib.open(library) catch return null;
    defer lib.close();
    return folderOf(lib.lookup(*const anyopaque, "gst_init_check") orelse return null, buffer);
}

fn folderOf(symbol: *const anyopaque, buffer: []u8) ?[:0]const u8 {
    var info: SymbolInfo = undefined;
    if (dladdr(symbol, &info) == 0) return null;
    const lib = std.fs.path.dirname(std.mem.span(info.file orelse return null)) orelse return null;
    return std.fmt.bufPrintSentinel(buffer, "{s}/gstreamer-1.0", .{lib}, 0) catch null;
}

const SymbolInfo = extern struct { file: ?[*:0]const u8, base: ?*anyopaque, name: ?[*:0]const u8, address: ?*anyopaque };
extern "c" fn dladdr(symbol: *const anyopaque, info: *SymbolInfo) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
