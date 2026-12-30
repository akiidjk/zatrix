//! What calls need of the GStreamer of the system, in the media helper only. It is found at run time, so no
//! build needs it.
const std = @import("std");
const builtin = @import("builtin");
const GStreamer = @This();

pub const Object = opaque {};
pub const Structure = opaque {};
pub const Promise = opaque {};
/// The parts of these that GStreamer 1 promises to keep.
pub const Message = extern struct { object: [64]u8 align(8), type: c_int, timestamp: u64, source: *Object };
pub const Event = extern struct { object: [64]u8 align(8), type: c_int };
pub const ProbeInfo = extern struct { type: c_uint, id: c_ulong, data: ?*anyopaque, offset: u64, size: c_uint };
pub const Description = extern struct { type: c_int, sdp: *anyopaque };

pub const state = struct {
    pub const none = 1;
    pub const ready = 2;
    pub const playing = 4;
};
pub const message_error = 1 << 1;
pub const message_latency = 1 << 19;
pub const event_eos = 28174;
pub const event_reconfigure = 61441;
pub const probe_events = 1 << 6;
pub const probe_events_upstream = 1 << 7;
pub const sdp_offer = 1;
pub const sdp_answer = 3;
const replied = 2;

pub const Callback = *const anyopaque;

const Core = struct {
    gst_init_check: *const fn (?*c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    gst_debug_set_active: *const fn (c_int) callconv(.c) void,
    gst_pipeline_new: *const fn (?[*:0]const u8) callconv(.c) *Object,
    gst_pipeline_use_clock: *const fn (*Object, ?*Object) callconv(.c) void,
    gst_system_clock_obtain: *const fn () callconv(.c) *Object,
    gst_pipeline_get_bus: *const fn (*Object) callconv(.c) *Object,
    gst_bus_pop_filtered: *const fn (*Object, c_int) callconv(.c) ?*Message,
    gst_bin_recalculate_latency: *const fn (*Object) callconv(.c) c_int,
    gst_bin_add: *const fn (*Object, *Object) callconv(.c) c_int,
    gst_bin_remove: *const fn (*Object, *Object) callconv(.c) c_int,
    gst_bin_get_by_name: *const fn (*Object, [*:0]const u8) callconv(.c) ?*Object,
    gst_parse_bin_from_description: *const fn ([*:0]const u8, c_int, *?*anyopaque) callconv(.c) ?*Object,
    gst_element_factory_make: *const fn ([*:0]const u8, ?[*:0]const u8) callconv(.c) ?*Object,
    gst_element_set_state: *const fn (*Object, c_int) callconv(.c) c_int,
    gst_element_sync_state_with_parent: *const fn (*Object) callconv(.c) c_int,
    gst_element_get_static_pad: *const fn (*Object, [*:0]const u8) callconv(.c) ?*Object,
    gst_element_request_pad_simple: *const fn (*Object, [*:0]const u8) callconv(.c) ?*Object,
    gst_pad_link: *const fn (*Object, *Object) callconv(.c) c_int,
    gst_pad_unlink: *const fn (*Object, *Object) callconv(.c) c_int,
    gst_pad_get_peer: *const fn (*Object) callconv(.c) ?*Object,
    gst_pad_get_current_caps: *const fn (*Object) callconv(.c) ?*Object,
    gst_pad_add_probe: *const fn (*Object, c_uint, *const fn (*Object, *ProbeInfo, ?*anyopaque) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_ulong,
    gst_caps_from_string: *const fn ([*:0]const u8) callconv(.c) ?*Object,
    gst_caps_get_structure: *const fn (*Object, c_uint) callconv(.c) ?*Structure,
    gst_structure_get_int: *const fn (*Structure, [*:0]const u8, *c_int) callconv(.c) c_int,
    gst_structure_has_field: *const fn (*Structure, [*:0]const u8) callconv(.c) c_int,
    gst_structure_get_string: *const fn (*Structure, [*:0]const u8) callconv(.c) ?[*:0]const u8,
    gst_structure_get: *const fn (*Structure, [*:0]const u8, ...) callconv(.c) c_int,
    gst_buffer_get_size: *const fn (*Object) callconv(.c) usize,
    gst_buffer_extract: *const fn (*Object, usize, [*]u8, usize) callconv(.c) usize,
    gst_object_has_as_ancestor: *const fn (*Object, *Object) callconv(.c) c_int,
    gst_object_ref: *const fn (*Object) callconv(.c) *Object,
    gst_object_unref: *const fn (*Object) callconv(.c) void,
    gst_mini_object_unref: *const fn (*anyopaque) callconv(.c) void,
    gst_promise_new: *const fn () callconv(.c) *Promise,
    gst_promise_wait: *const fn (*Promise) callconv(.c) c_int,
    gst_promise_get_reply: *const fn (*Promise) callconv(.c) ?*Structure,
    // Of the GObject and GLib that it brings.
    g_object_set: *const fn (*Object, [*:0]const u8, ...) callconv(.c) void,
    g_object_get: *const fn (*Object, [*:0]const u8, ...) callconv(.c) void,
    g_signal_connect_data: *const fn (*Object, [*:0]const u8, Callback, ?*anyopaque, ?*anyopaque, c_int) callconv(.c) c_ulong,
    g_signal_emit_by_name: *const fn (*Object, [*:0]const u8, ...) callconv(.c) void,
    g_error_get_type: *const fn () callconv(.c) usize,
    g_free: *const fn (?*anyopaque) callconv(.c) void,
    g_clear_error: *const fn (*?*anyopaque) callconv(.c) void,
    g_log_set_writer_func: *const fn (*const fn (c_int, ?*const anyopaque, usize, ?*anyopaque) callconv(.c) c_int, ?*anyopaque, ?*anyopaque) callconv(.c) void,
};
const Sdp = struct {
    gst_sdp_message_new_from_text: *const fn ([*:0]const u8, *?*anyopaque) callconv(.c) c_int,
    gst_sdp_message_as_text: *const fn (*anyopaque) callconv(.c) ?[*:0]u8,
};
const Webrtc = struct {
    gst_webrtc_session_description_new: *const fn (c_int, *anyopaque) callconv(.c) *Description,
    gst_webrtc_session_description_free: *const fn (*Description) callconv(.c) void,
    gst_webrtc_session_description_get_type: *const fn () callconv(.c) usize,
};

core: Core,
/// Null without the parts for a call. The preview needs only the rest.
call: ?struct { sdp: Sdp, webrtc: Webrtc },

/// Never closed, as GLib cannot be unloaded.
pub fn load() ?GStreamer {
    if (builtin.os.tag != .linux) return null;
    const core = lookup(Core, "libgstreamer-1.0.so.0") orelse return null;
    // A log would have the addresses and credentials of a call.
    for ([_][*:0]const u8{ "GST_DEBUG", "GST_DEBUG_FILE", "GST_DEBUG_DUMP_DOT_DIR", "GST_TRACERS", "NICE_DEBUG", "G_MESSAGES_DEBUG" }) |name| _ = unsetenv(name);
    core.g_log_set_writer_func(discard, null, null);
    if (core.gst_init_check(null, null, null) == 0) return null;
    core.gst_debug_set_active(0);
    const sdp = lookup(Sdp, "libgstsdp-1.0.so.0");
    const webrtc = lookup(Webrtc, "libgstwebrtc-1.0.so.0");
    return .{ .core = core, .call = if (sdp != null and webrtc != null) .{ .sdp = sdp.?, .webrtc = webrtc.? } else null };
}

fn lookup(comptime Api: type, library: []const u8) ?Api {
    var lib = std.DynLib.open(library) catch return null;
    var api: Api = undefined;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        @field(api, name) = lib.lookup(@FieldType(Api, name), name) orelse return null;
    }
    return api;
}

fn discard(_: c_int, _: ?*const anyopaque, _: usize, _: ?*anyopaque) callconv(.c) c_int {
    const handled = 1;
    return handled;
}

extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Pads that lead nowhere become `sink` and `src` of the bin. Null if an element is missing.
pub fn parseBin(self: *const GStreamer, description: [*:0]const u8) ?*Object {
    var problem: ?*anyopaque = null;
    const bin = self.core.gst_parse_bin_from_description(description, 1, &problem);
    if (problem == null) return bin;
    self.core.g_clear_error(&problem);
    if (bin) |partial| self.core.gst_object_unref(partial);
    return null;
}

/// Sets a text of an element inside `bin`.
pub fn setText(self: *const GStreamer, bin: *Object, element: [*:0]const u8, property: [*:0]const u8, value: [*:0]const u8) void {
    const found = self.core.gst_bin_get_by_name(bin, element) orelse return;
    defer self.core.gst_object_unref(found);
    self.core.g_object_set(found, property, value, @as(?*anyopaque, null));
}

pub fn setNumber(self: *const GStreamer, object: *Object, property: [*:0]const u8, value: c_int) void {
    self.core.g_object_set(object, property, value, @as(?*anyopaque, null));
}

/// Links two static pads. A request pad of WebRTC is linked by the caller.
pub fn link(self: *const GStreamer, from: *Object, to: *Object) bool {
    const source = self.core.gst_element_get_static_pad(from, "src") orelse return false;
    defer self.core.gst_object_unref(source);
    const sink = self.core.gst_element_get_static_pad(to, "sink") orelse return false;
    defer self.core.gst_object_unref(sink);
    return self.core.gst_pad_link(source, sink) == 0;
}

/// Makes an offer or an answer, which the caller frees. Waits for the thread of WebRTC, so no callback of it
/// may wait for the caller.
pub fn create(self: *const GStreamer, webrtc: *Object, is_offer: bool) ?*Description {
    const promise = self.core.gst_promise_new();
    defer self.core.gst_mini_object_unref(promise);
    self.core.g_signal_emit_by_name(webrtc, if (is_offer) "create-offer" else "create-answer", @as(?*anyopaque, null), promise);
    if (self.core.gst_promise_wait(promise) != replied) return null;
    const reply = self.core.gst_promise_get_reply(promise) orelse return null;
    var found: ?*Description = null;
    _ = self.core.gst_structure_get(reply, if (is_offer) "offer" else "answer", self.call.?.webrtc.gst_webrtc_session_description_get_type(), &found, @as(?*anyopaque, null));
    return found;
}

/// False if WebRTC refuses it.
pub fn set(self: *const GStreamer, webrtc: *Object, is_local: bool, description: *Description) bool {
    const promise = self.core.gst_promise_new();
    defer self.core.gst_mini_object_unref(promise);
    self.core.g_signal_emit_by_name(webrtc, if (is_local) "set-local-description" else "set-remote-description", description, promise);
    if (self.core.gst_promise_wait(promise) != replied) return false;
    const reply = self.core.gst_promise_get_reply(promise) orelse return true;
    var problem: ?*anyopaque = null;
    _ = self.core.gst_structure_get(reply, "error", self.core.g_error_get_type(), &problem, @as(?*anyopaque, null));
    if (problem == null) return true;
    self.core.g_clear_error(&problem);
    return false;
}

/// Null for text that is no description.
pub fn describe(self: *const GStreamer, is_offer: bool, text: [*:0]const u8) ?*Description {
    var message: ?*anyopaque = null;
    if (self.call.?.sdp.gst_sdp_message_new_from_text(text, &message) != 0) return null;
    return self.call.?.webrtc.gst_webrtc_session_description_new(if (is_offer) sdp_offer else sdp_answer, message.?);
}
