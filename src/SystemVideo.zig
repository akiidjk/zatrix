//! Decodes the pictures of a video with the GStreamer of the system, in the helper of
//! `VideoHelper.zig` only. `SystemClip.zig` says how.
//!
//! The demuxer fills a queue of packets, and the decoder gets them one by one, so that a small piece of
//! the file never becomes more pictures than the decoder holds anyway.
const std = @import("std");
const builtin = @import("builtin");
const SystemClip = @import("SystemClip.zig");
const yuv = @import("yuv.zig");
const MediaPlayer = @import("MediaPlayer.zig");
const SystemVideo = @This();
const Text = []const u8;
const Api = SystemClip.Api;
const Element = SystemClip.Element;
const Pad = SystemClip.Pad;
const Event = SystemClip.Event;
const Buffer = SystemClip.Buffer;
const Segment = SystemClip.Segment;
const Caps = SystemClip.Caps;
const none = SystemClip.none;
const flow_ok = SystemClip.flow_ok;
const flow_error = SystemClip.flow_error;
const gpa = std.heap.c_allocator;
const ns_per_ms = std.time.ns_per_ms;

/// A little more than 4K, in either direction.
pub const max_stored_pixels = 4096 * 2304;
/// Far more than a piece of a file holds.
const max_queued = 1 << 14;
/// How long one answer may keep the app from asking for something else, but for the picture in work.
pub const slice_ns = 40 * ns_per_ms;
/// Pictures so late are not worth the conversion, unless there was none for a while.
pub const late_ms = 80;
pub const max_skipped = 2;
/// A decoder so late cannot keep up. It goes on with a key frame that is not over yet.
pub const lost_ms = 1500;

const Codec = enum { h264, h265, vp8, vp9, av1 };
const Decoder = struct {
    sink: *Pad,
    src: *Pad,
    /// What loses pictures if it goes on after the end of a file, in the order of the data.
    fresh: ?[2]*Element = null,
};

pub const Format = struct {
    width: usize,
    height: usize,
    /// Of a pixel, to its height.
    aspect: f64,
    colors: yuv.Colors,
};

const Item = union(enum) { packet: *Buffer, caps: *Caps, segment: Segment };
const Picture = struct { buffer: *Buffer, format: Format, ms: u64 };

pub const Want = struct { clock_ms: u64, width: usize, height: usize };
pub const Answer = union(enum) {
    picture: struct { ms: u64, width: u32, height: u32, bgra: Text },
    /// Ask again.
    more,
    /// Where the last picture ends.
    end: u64,
};

var self: SystemVideo = undefined;

api: Api,
clip: *SystemClip,
/// Takes the packets of the track.
packets: *Pad,
/// Gives them to the decoder.
feed: *Pad,
pictures: *Pad,
decoders: std.EnumArray(Codec, ?Decoder) = .initFill(null),
codec: ?Codec = null,
track: ?*Pad = null,
orientation: yuv.Orientation = .{},
/// Of the packets that arrive, and of those that the decoder has.
arriving: Segment = undefined,
segment: Segment = undefined,
queue: std.ArrayList(Item) = .empty,
queue_at: usize = 0,
format: ?Format = null,
decoded: std.ArrayList(Picture) = .empty,
/// The decoder gets nothing more.
drained: bool = false,
/// After a seek, the time whose picture is wanted, and the last one before it so far.
target: ?u64 = null,
held: ?Picture = null,
/// What happens to the packets that arrive.
passing: enum { all, none, from_key } = .all,
passed: usize = 0,
scan_ms: u64 = 0,
/// The last key frame up to `scan_ms`, as a number of packets.
key: usize = 0,
/// Where the last packet ends.
last_ns: u64 = 0,
clock_ms: u64 = 0,
to_key: bool = false,
skipped: usize = 0,
length_ms: u64 = 0,
end_ms: u64 = 0,
converter: yuv.Converter = .{ .gpa = gpa },
out: std.ArrayList(u8) = .empty,

/// Null if the system has no GStreamer that decodes video. For the start of the helper.
pub fn load() ?*SystemVideo {
    const clip = SystemClip.load(padAdded) orelse return null;
    const api = clip.api;
    self = .{
        .api = api,
        .clip = clip,
        .packets = clip.makeSink("ANY", packetEvent, packetChain) orelse return null,
        .feed = api.gst_pad_new("src", 1) orelse return null,
        // Anything else would need other conversions, and is refused.
        .pictures = clip.makeSink("video/x-raw,format=I420", pictureEvent, pictureChain) orelse return null,
    };
    if (api.gst_pad_set_active(self.feed, 1) == 0) return null;
    var any = false;
    for (std.enums.values(Codec)) |codec| {
        const known: []const struct { Text, [*:0]const u8 } = switch (codec) {
            .h264 => &.{ .{ "libav", "avdec_h264" }, .{ "openh264", "openh264dec" } },
            .h265 => &.{.{ "libav", "avdec_h265" }},
            .vp8 => &.{.{ "vpx", "vp8dec" }},
            .vp9 => &.{.{ "vpx", "vp9dec" }},
            .av1 => &.{ .{ "dav1d", "dav1ddec" }, .{ "aom", "av1dec" } },
        };
        for (known) |names| {
            const decoder = self.makeDecoder(names[0], names[1]) orelse continue;
            self.decoders.set(codec, decoder);
            any = true;
            break;
        }
    }
    return if (any) &self else null;
}

fn makeDecoder(video: *SystemVideo, plugin: Text, name: [*:0]const u8) ?Decoder {
    const api = video.api;
    const element = video.clip.make(plugin, name) orelse return null;
    // Whichever of these it knows. The sandbox has no threads.
    for ([_][*:0]const u8{ "max-threads", "threads", "n-threads" }) |property| api.gst_util_set_object_arg(element, property, "1");
    var decoder: Decoder = .{ .sink = api.gst_element_get_static_pad(element, "sink") orelse return null, .src = api.gst_element_get_static_pad(element, "src") orelse return null };
    if (std.mem.eql(u8, plugin, "openh264")) {
        // It does not take packets as they are in the file.
        const parser = video.clip.make("videoparsersbad", "h264parse") orelse return null;
        if (api.gst_pad_link(api.gst_element_get_static_pad(parser, "src") orelse return null, decoder.sink) != 0) return null;
        if (api.gst_element_set_state(parser, SystemClip.state_playing) == 0) return null;
        decoder.sink = api.gst_element_get_static_pad(parser, "sink") orelse return null;
        decoder.fresh = .{ parser, element };
    }
    return if (api.gst_element_set_state(element, SystemClip.state_playing) == 0) null else decoder;
}

/// `bytes` have to stay as long as the helper.
pub fn open(video: *SystemVideo, bytes: Text) error{Unsupported}!*SystemVideo {
    try video.clip.open(bytes);
    while (video.decoded.items.len == 0) if (!video.advance()) return error.Unsupported;
    var ns: i64 = 0;
    if (video.track) |track| if (video.api.gst_pad_query_duration(track, SystemClip.format_time, &ns) != 0 and ns > 0) {
        video.length_ms = @intCast(@divFloor(ns, ns_per_ms));
    };
    if (video.clip.isFragmented()) {
        video.scan(0);
        video.length_ms = video.last_ns / ns_per_ms;
        video.seek(0);
    }
    return video;
}

/// Wipes what it decoded. The copies inside the decoder go with the process.
pub fn close(video: *SystemVideo) void {
    video.converter.deinit();
    std.crypto.secureZero(u8, video.out.allocatedSlice());
    video.out.deinit(gpa);
}

/// 0 if the file does not say.
pub fn length(video: *const SystemVideo) u64 {
    return video.length_ms;
}

/// The next picture is then the one that shows at `ms`, not the key frame before it.
pub fn seek(video: *SystemVideo, ms: u64) void {
    // Beyond the end a demuxer mixes up its times.
    const to: u64 = @min(ms, if (video.length_ms > 0) video.length_ms else MediaPlayer.max_duration_ms);
    video.reset();
    // To the end of the millisecond, as the times of pictures are cut to whole ones.
    if (!video.clip.seek(video.packets, @intCast((to + 1) * ns_per_ms - 1))) {
        video.scan(to);
        video.passing = .from_key;
        video.track = null;
        video.clip.restart();
    }
    video.target = to;
    video.clock_ms = to;
}

/// Lets all packets pass by, which finds the key frame for `ms`.
fn scan(video: *SystemVideo, ms: u64) void {
    video.reset();
    video.passing = .none;
    video.scan_ms = ms;
    video.key = 0;
    video.track = null;
    video.clip.restart();
    while (video.clip.feed()) {}
    video.reset();
}

/// Forgets all packets and pictures.
fn reset(video: *SystemVideo) void {
    const api = video.api;
    for (video.queue.items[video.queue_at..]) |item| video.drop(item);
    video.queue.clearRetainingCapacity();
    video.queue_at = 0;
    if (video.codec) |codec| {
        _ = api.gst_pad_push_event(video.feed, api.gst_event_new_flush_start());
        _ = api.gst_pad_push_event(video.feed, api.gst_event_new_flush_stop(1));
        if (video.drained) if (video.decoders.get(codec).?.fresh) |elements| {
            for ([_]c_int{ SystemClip.state_ready, SystemClip.state_playing }) |state| {
                for (elements) |element| _ = api.gst_element_set_state(element, state);
            }
            _ = api.gst_pad_push_event(video.feed, api.gst_event_new_stream_start("clip"));
            if (api.gst_pad_get_current_caps(video.feed)) |caps| {
                _ = api.gst_pad_push_event(video.feed, api.gst_event_new_caps(caps));
                api.gst_mini_object_unref(caps);
            }
        };
        video.startSegment();
    }
    for (video.decoded.items) |picture| api.gst_mini_object_unref(picture.buffer);
    video.decoded.clearRetainingCapacity();
    video.hold(null);
    video.target = null;
    video.passing = .all;
    video.passed = 0;
    video.drained = false;
    video.to_key = false;
    video.skipped = 0;
    video.end_ms = 0;
}

fn drop(video: *SystemVideo, item: Item) void {
    switch (item) {
        .packet => |packet| video.api.gst_mini_object_unref(packet),
        .caps => |caps| video.api.gst_mini_object_unref(caps),
        .segment => {},
    }
}

fn hold(video: *SystemVideo, picture: ?Picture) void {
    if (video.held) |old| video.api.gst_mini_object_unref(old.buffer);
    video.held = picture;
}

/// Of all times, so that the decoder leaves nothing out. This file looks at the times itself.
fn startSegment(video: *SystemVideo) void {
    var segment: Segment = undefined;
    video.api.gst_segment_init(&segment, SystemClip.format_time);
    _ = video.api.gst_pad_push_event(video.feed, video.api.gst_event_new_segment(&segment));
}

/// The picture stays until the next call.
pub fn next(video: *SystemVideo, want: Want) Answer {
    const start = now();
    video.clock_ms = want.clock_ms;
    while (true) {
        while (video.decoded.items.len > 0) {
            const picture = video.decoded.items[0];
            if (video.target) |target| {
                if (picture.ms <= target) {
                    video.hold(video.decoded.orderedRemove(0));
                    continue;
                }
                video.target = null;
                if (video.held != null) return video.show(want);
            }
            video.hold(video.decoded.orderedRemove(0));
            if (picture.ms + late_ms < want.clock_ms and video.skipped < max_skipped) {
                video.skipped += 1;
                continue;
            }
            return video.show(want);
        }
        if (now() - start > slice_ns) return .more;
        if (video.advance()) continue;
        // Nothing comes after it.
        if (video.target != null and video.held != null) {
            video.target = null;
            return video.show(want);
        }
        return .{ .end = video.end_ms };
    }
}

fn now() i128 {
    // `load` finds nothing there.
    if (builtin.os.tag != .linux) unreachable;
    var time: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &time);
    return @as(i128, time.sec) * std.time.ns_per_s + time.nsec;
}

/// Converts the picture that is held.
fn show(video: *SystemVideo, want: Want) Answer {
    video.skipped = 0;
    defer video.hold(null);
    const picture = video.held.?;
    const failed: Answer = .{ .end = video.end_ms };
    var map: SystemClip.MapInfo = undefined;
    const read = 1;
    if (video.api.gst_buffer_map(picture.buffer, &map, read) == 0) return failed;
    defer video.api.gst_buffer_unmap(picture.buffer, &map);
    const stored = yuv.Picture.of(map.data[0..map.size], picture.format.width, picture.format.height) orelse return failed;
    const size = fit(picture.format, video.orientation, want);
    video.out.clearRetainingCapacity();
    const out = video.out.addManyAsSlice(gpa, size[0] * size[1] * 4) catch return failed;
    video.converter.convert(stored, picture.format.colors, video.orientation, size[0], size[1], out) catch return failed;
    return .{ .picture = .{ .ms = picture.ms, .width = @intCast(size[0]), .height = @intCast(size[1]), .bgra = out } };
}

/// Never larger than the picture is.
pub fn fit(format: Format, orientation: yuv.Orientation, want: Want) [2]usize {
    var width = @as(f64, @floatFromInt(format.width)) * format.aspect;
    var height: f64 = @floatFromInt(format.height);
    if (orientation.swapsSides()) std.mem.swap(f64, &width, &height);
    const pixels: f64 = MediaPlayer.max_frame_pixels;
    const scale = @min(1, @as(f64, @floatFromInt(want.width)) / width, @as(f64, @floatFromInt(want.height)) / height, @sqrt(pixels / (width * height)));
    return .{ side(width * scale), side(height * scale) };
}

fn side(value: f64) usize {
    // What should be whole may come out just below.
    return @intFromFloat(std.math.clamp(@floor(value + 1e-6), 1, yuv.max_side));
}

/// One packet for the decoder, or one piece of the file for the demuxer. False if both are at the end.
fn advance(video: *SystemVideo) bool {
    if (video.drained) return false;
    if (video.queue_at < video.queue.items.len) {
        const item = video.queue.items[video.queue_at];
        video.queue_at += 1;
        if (!video.give(item)) video.drained = true;
        return true;
    }
    video.queue.clearRetainingCapacity();
    video.queue_at = 0;
    if (video.clip.feed()) return true;
    video.drained = true;
    if (video.codec == null) return false;
    _ = video.api.gst_pad_push_event(video.feed, video.api.gst_event_new_eos());
    return true;
}

/// False if the decoder takes nothing more.
fn give(video: *SystemVideo, item: Item) bool {
    const api = video.api;
    switch (item) {
        .segment => |segment| {
            // Pictures that the decoder still holds get the new one too, which only files with several
            // edits can tell.
            video.segment = segment;
            return true;
        },
        .caps => |caps| {
            defer api.gst_mini_object_unref(caps);
            const codec = video.codecOf(caps) orelse return false;
            const first = video.codec == null;
            if (first) {
                const decoder = video.decoders.get(codec).?;
                if (api.gst_pad_link(decoder.src, video.pictures) != 0 or api.gst_pad_link(video.feed, decoder.sink) != 0) return false;
                video.codec = codec;
                _ = api.gst_pad_push_event(video.feed, api.gst_event_new_stream_start("clip"));
            }
            if (video.codec != codec) return false;
            if (api.gst_pad_push_event(video.feed, api.gst_event_new_caps(caps)) == 0) return false;
            if (first) video.startSegment();
            return true;
        },
        .packet => |packet| {
            if (video.codec == null or video.isLost(packet)) {
                // Its picture has a time, even if nobody sees it.
                if (packet.pts != none) video.lasts(msOf(video.segment, packet.pts) orelse 0, packet.duration);
                api.gst_mini_object_unref(packet);
                return true;
            }
            return api.gst_pad_push(video.feed, packet) == flow_ok;
        },
    }
}

fn isKey(packet: *const Buffer) bool {
    const delta_unit = 1 << 13;
    return packet.flags & delta_unit == 0;
}

/// Whether to leave a packet out, as the decoder is far behind the clock.
fn isLost(video: *SystemVideo, packet: *const Buffer) bool {
    if (video.target != null or packet.pts == none) return false;
    const ms = msOf(video.segment, packet.pts) orelse return video.to_key;
    if (isKey(packet)) {
        if (ms + late_ms >= video.clock_ms) video.to_key = false;
    } else if (ms + lost_ms < video.clock_ms) video.to_key = true;
    return video.to_key;
}

/// Null for what the file hides.
fn msOf(segment: Segment, pts: u64) ?u64 {
    return if (nsOf(segment, pts)) |ns| ns / ns_per_ms else null;
}

fn nsOf(segment: Segment, pts: u64) ?u64 {
    if (segment.stop != none and pts >= segment.stop) return null;
    const ns = @as(i128, pts) - segment.start + segment.time;
    return if (ns < 0) null else @intCast(@min(ns, std.math.maxInt(u32) * ns_per_ms));
}

test "a packet from before the start of its segment has a time if the segment plays later" {
    var segment = std.mem.zeroes(Segment);
    segment.start = 10 * ns_per_ms;
    segment.stop = none;
    try std.testing.expectEqual(null, nsOf(segment, 4 * ns_per_ms));
    segment.time = 20 * ns_per_ms;
    try std.testing.expectEqual(14 * ns_per_ms, nsOf(segment, 4 * ns_per_ms));
    try std.testing.expectEqual(std.math.maxInt(u32), msOf(segment, none - 1));
}

fn codecOf(video: *const SystemVideo, caps: *Caps) ?Codec {
    const api = video.api;
    const format = api.gst_caps_get_structure(caps, 0) orelse return null;
    var width: c_int = 0;
    var height: c_int = 0;
    // Before the decoder takes memory for them. Without a size here it is checked later.
    if (api.gst_structure_get_int(format, "width", &width) != 0 and api.gst_structure_get_int(format, "height", &height) != 0 and !isSize(width, height)) return null;
    const names: std.EnumArray(Codec, [*:0]const u8) = .init(.{ .h264 = "video/x-h264", .h265 = "video/x-h265", .vp8 = "video/x-vp8", .vp9 = "video/x-vp9", .av1 = "video/x-av1" });
    return for (std.enums.values(Codec)) |codec| {
        if (api.gst_structure_has_name(format, names.get(codec)) != 0) break if (video.decoders.get(codec) != null) codec else null;
    } else null;
}

fn isSize(width: c_int, height: c_int) bool {
    return width > 0 and height > 0 and width <= yuv.max_side and height <= yuv.max_side and @as(i64, width) * height <= max_stored_pixels;
}

/// Shows the first track that the system can decode.
fn padAdded(_: *Element, pad: *Pad, _: ?*anyopaque) callconv(.c) void {
    const api = self.api;
    if (self.track != null) return;
    const caps = api.gst_pad_get_current_caps(pad) orelse return;
    defer api.gst_mini_object_unref(caps);
    if (self.codecOf(caps) == null) return;
    if (api.gst_pad_link(pad, self.packets) == 0) self.track = pad;
}

fn packetEvent(pad: *Pad, parent: ?*anyopaque, event: *Event) callconv(.c) c_int {
    const api = self.api;
    switch (event.type) {
        SystemClip.event_segment => {
            var segment: ?*const Segment = null;
            api.gst_event_parse_segment(event, &segment);
            if (segment) |new| if (new.format == SystemClip.format_time) {
                self.arriving = new.*;
                _ = self.enqueue(.{ .segment = new.* });
            };
        },
        SystemClip.event_caps => {
            var caps: ?*Caps = null;
            api.gst_event_parse_caps(event, &caps);
            if (caps) |new| {
                _ = api.gst_mini_object_ref(new);
                if (!self.enqueue(.{ .caps = new })) api.gst_mini_object_unref(new);
            }
        },
        SystemClip.event_tag => {
            var tags: ?*SystemClip.TagList = null;
            api.gst_event_parse_tag(event, &tags);
            var text: ?[*:0]const u8 = null;
            if (tags) |list| if (api.gst_tag_list_peek_string_index(list, "image-orientation", 0, &text) != 0) {
                self.orientation = orientationOf(std.mem.span(text.?));
            };
        },
        else => {},
    }
    return api.gst_pad_event_default(pad, parent, event);
}

fn enqueue(video: *SystemVideo, item: Item) bool {
    if (video.passing == .none or video.queue.items.len >= max_queued) return false;
    video.queue.append(gpa, item) catch return false;
    return true;
}

fn packetChain(_: *Pad, _: ?*anyopaque, packet: *Buffer) callconv(.c) c_int {
    const api = self.api;
    const number = self.passed;
    self.passed += 1;
    if (self.passing == .none) {
        defer api.gst_mini_object_unref(packet);
        if (packet.pts == none) return flow_ok;
        const ns = nsOf(self.arriving, packet.pts) orelse return flow_ok;
        if (isKey(packet) and ns / ns_per_ms <= self.scan_ms) self.key = number;
        self.last_ns = @max(self.last_ns, ns +| if (packet.duration == none) 0 else packet.duration);
        return flow_ok;
    }
    if (self.passing == .from_key and number < self.key) {
        api.gst_mini_object_unref(packet);
        return flow_ok;
    }
    if (self.enqueue(.{ .packet = packet })) return flow_ok;
    api.gst_mini_object_unref(packet);
    return flow_error;
}

fn pictureEvent(pad: *Pad, parent: ?*anyopaque, event: *Event) callconv(.c) c_int {
    if (event.type == SystemClip.event_caps) {
        var caps: ?*Caps = null;
        self.api.gst_event_parse_caps(event, &caps);
        self.format = if (caps) |new| self.formatOf(new) else null;
    }
    return self.api.gst_pad_event_default(pad, parent, event);
}

/// Null for what cannot be shown as it should look.
fn formatOf(video: *const SystemVideo, caps: *Caps) ?Format {
    const api = video.api;
    const format = api.gst_caps_get_structure(caps, 0) orelse return null;
    var width: c_int = 0;
    var height: c_int = 0;
    if (api.gst_structure_get_int(format, "width", &width) == 0 or api.gst_structure_get_int(format, "height", &height) == 0) return null;
    if (!isSize(width, height)) return null;
    var numerator: c_int = 1;
    var denominator: c_int = 1;
    _ = api.gst_structure_get_fraction(format, "pixel-aspect-ratio", &numerator, &denominator);
    const aspect = if (numerator > 0 and denominator > 0) @as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator)) else 1;
    const name = api.gst_structure_get_string(format, "colorimetry");
    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        // Nothing real is beyond.
        .aspect = if (aspect > 0.1 and aspect < 10) aspect else 1,
        .colors = colorsOf(if (name) |text| std.mem.span(text) else "", @intCast(height)) orelse return null,
    };
}

/// Of a name, or of the numbers of range, matrix, transfer and primaries, which GStreamer never changes.
/// Null for HDR and wide colours.
fn colorsOf(name: Text, height: usize) ?yuv.Colors {
    // As most players do for files that do not say.
    const usual: yuv.Matrix = if (height > 576) .bt709 else .bt601;
    if (name.len == 0) return .{ .matrix = usual };
    if (std.mem.eql(u8, name, "bt601")) return .{ .matrix = .bt601 };
    if (std.mem.eql(u8, name, "bt709")) return .{ .matrix = .bt709 };
    var numbers: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, name, ':');
    for (&numbers) |*number| number.* = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null) return null;
    const range, const matrix, const transfer, const primaries = numbers;
    const full = 1;
    const bt2020 = 7;
    const pq = 14;
    const hlg = 15;
    // The other curves look alike.
    if (range > 2 or primaries == bt2020 or transfer == pq or transfer == hlg) return null;
    return .{
        .full_range = range == full,
        .matrix = switch (matrix) {
            0 => usual,
            3 => .bt709,
            // FCC differs from BT.601 by a hundredth.
            2, 4 => .bt601,
            else => return null,
        },
    };
}

fn orientationOf(name: Text) yuv.Orientation {
    const mirrored = std.mem.startsWith(u8, name, "flip-");
    const turn = if (mirrored) name["flip-".len..] else name;
    return .{ .mirrored = mirrored, .quarters = for ([_]Text{ "rotate-0", "rotate-90", "rotate-180", "rotate-270" }, 0..) |known, quarters| {
        if (std.mem.eql(u8, turn, known)) break @intCast(quarters);
    } else 0 };
}

fn pictureChain(_: *Pad, _: ?*anyopaque, buffer: *Buffer) callconv(.c) c_int {
    const api = self.api;
    const format = self.format orelse {
        api.gst_mini_object_unref(buffer);
        return flow_error;
    };
    const ms = if (buffer.pts == none) self.end_ms else msOf(self.segment, buffer.pts) orelse {
        api.gst_mini_object_unref(buffer);
        return flow_ok;
    };
    self.decoded.append(gpa, .{ .buffer = buffer, .format = format, .ms = ms }) catch {
        api.gst_mini_object_unref(buffer);
        return flow_error;
    };
    self.lasts(ms, buffer.duration);
    return flow_ok;
}

fn lasts(video: *SystemVideo, ms: u64, duration: u64) void {
    const usual_ns = 40 * ns_per_ms;
    const ns = if (duration == none or duration == 0) usual_ns else @min(duration, std.time.ns_per_hour);
    video.end_ms = @max(video.end_ms, ms + ns / ns_per_ms);
}
