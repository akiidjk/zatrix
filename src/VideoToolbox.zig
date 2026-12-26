//! The decoders of macOS, for `Mp4Video.zig` and `Mp4Sound.zig`. Nothing is linked: a system without one
//! of these functions has no decoder.
//!
//! The sandbox allows no service and no driver. A connection from before it stays, and VideoToolbox
//! keeps the one to its decoder after a first picture. So `load` decodes one of our own.
const std = @import("std");
const Mp4 = @import("Mp4.zig");
const Pictures = @import("Mp4Video.zig").Pictures;
const Samples = @import("Mp4Sound.zig").Samples;
const Text = []const u8;
const gpa = std.heap.c_allocator;

const Ref = *const anyopaque;
const Status = i32;
const Time = extern struct { value: i64, scale: i32 = std.time.ns_per_s / @import("Mp4Video.zig").ns_per_tick, flags: u32 = 1, epoch: i64 = 0 };
const Timing = extern struct { duration: Time, shown: Time, decoded: Time };
const invalid: Time = .{ .value = 0, .scale = 0, .flags = 0 };
const Output = extern struct {
    call: *const fn (?*anyopaque, ?*anyopaque, Status, u32, ?Ref, Time, Time) callconv(.c) void,
    context: ?*anyopaque = null,
};

/// Each has the name of its function or constant.
const VideoApi = struct {
    CFRelease: *const fn (Ref) callconv(.c) void,
    CFNumberCreate: *const fn (?Ref, isize, *const i32) callconv(.c) ?Ref,
    CFDictionaryCreate: *const fn (?Ref, [*]const Ref, [*]const Ref, isize, Ref, Ref) callconv(.c) ?Ref,
    kCFTypeDictionaryKeyCallBacks: Ref,
    kCFTypeDictionaryValueCallBacks: Ref,
    kCFBooleanTrue: *const Ref,
    CMVideoFormatDescriptionCreateFromH264ParameterSets: *const fn (?Ref, usize, [*]const [*]const u8, [*]const usize, c_int, *?Ref) callconv(.c) Status,
    CMVideoFormatDescriptionCreateFromHEVCParameterSets: *const fn (?Ref, usize, [*]const [*]const u8, [*]const usize, c_int, ?Ref, *?Ref) callconv(.c) Status,
    CMBlockBufferCreateWithMemoryBlock: *const fn (?Ref, [*]const u8, usize, Ref, ?Ref, usize, usize, u32, *?Ref) callconv(.c) Status,
    CMSampleBufferCreateReady: *const fn (?Ref, Ref, Ref, isize, isize, *const Timing, isize, *const usize, *?Ref) callconv(.c) Status,
    kCFAllocatorNull: *const Ref,
    CVPixelBufferLockBaseAddress: *const fn (Ref, u64) callconv(.c) Status,
    CVPixelBufferUnlockBaseAddress: *const fn (Ref, u64) callconv(.c) Status,
    CVPixelBufferGetPixelFormatType: *const fn (Ref) callconv(.c) u32,
    CVPixelBufferGetWidth: *const fn (Ref) callconv(.c) usize,
    CVPixelBufferGetHeight: *const fn (Ref) callconv(.c) usize,
    CVPixelBufferGetHeightOfPlane: *const fn (Ref, usize) callconv(.c) usize,
    CVPixelBufferGetBytesPerRowOfPlane: *const fn (Ref, usize) callconv(.c) usize,
    CVPixelBufferGetBaseAddressOfPlane: *const fn (Ref, usize) callconv(.c) ?[*]const u8,
    kCVPixelBufferPixelFormatTypeKey: *const Ref,
    VTDecompressionSessionCreate: *const fn (?Ref, Ref, ?Ref, ?Ref, *const Output, *?Ref) callconv(.c) Status,
    VTDecompressionSessionDecodeFrame: *const fn (Ref, Ref, u32, ?*anyopaque, ?*u32) callconv(.c) Status,
    VTDecompressionSessionWaitForAsynchronousFrames: *const fn (Ref) callconv(.c) Status,
    VTDecompressionSessionInvalidate: *const fn (Ref) callconv(.c) void,
    kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: *const Ref,
};

const frameworks = "/System/Library/Frameworks/";

fn lookUp(Api: type, libraries: []const [:0]const u8) ?Api {
    var api: Api = undefined;
    var handles: [4]?*anyopaque = @splat(null);
    for (libraries, handles[0..libraries.len]) |path, *handle| handle.* = std.c.dlopen(path, .{ .LAZY = true }) orelse return null;
    inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |name, T| {
        @field(api, name) = for (handles[0..libraries.len]) |handle| {
            if (std.c.dlsym(handle, name)) |address| break @as(T, @ptrCast(@alignCast(address)));
        } else return null;
    }
    return api;
}

pub const Video = struct {
    api: VideoApi,
    format: ?Ref = null,
    session: ?Ref = null,
    pixels: u32 = 0,

    pub fn load() ?Video {
        var self: Video = .{ .api = lookUp(VideoApi, &.{
            frameworks ++ "CoreFoundation.framework/CoreFoundation",
            frameworks ++ "CoreMedia.framework/CoreMedia",
            frameworks ++ "CoreVideo.framework/CoreVideo",
            frameworks ++ "VideoToolbox.framework/VideoToolbox",
        }) orelse return null };
        // Not every Mac has a decoder for the second.
        if (!self.warmUp(@embedFile("warm/h264.mp4"))) return null;
        _ = self.warmUp(@embedFile("warm/hevc.mp4"));
        return self;
    }

    fn warmUp(self: *Video, bytes: Text) bool {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const clip = Mp4.open(arena.allocator(), bytes) catch return false;
        const track = &(clip.video orelse return false);
        self.open(track) catch return false;
        defer self.close();
        var pictures: Pictures = .{};
        defer pictures.deinit();
        for (track.samples.items) |sample| if (!self.give(&pictures, clip.packet(sample), 0)) return false;
        self.drain(&pictures);
        return pictures.list.items.len > 0;
    }

    /// It has to stay where it is until `close`.
    pub fn open(self: *Video, track: *const Mp4.Track) error{Unsupported}!void {
        const api = &self.api;
        var units: [16][*]const u8 = undefined;
        var sizes: [16]usize = undefined;
        var count: usize = 0;
        var parameters: Mp4.Parameters = .of(track);
        while (parameters.next()) |unit| {
            if (count == units.len) return error.Unsupported;
            units[count] = unit.ptr;
            sizes[count] = unit.len;
            count += 1;
        }
        const header: c_int = @intCast(Mp4.unitHeader(track));
        const made = switch (track.codec) {
            .h264 => api.CMVideoFormatDescriptionCreateFromH264ParameterSets(null, count, &units, &sizes, header, &self.format),
            .h265 => api.CMVideoFormatDescriptionCreateFromHEVCParameterSets(null, count, &units, &sizes, header, null, &self.format),
            .aac => return error.Unsupported,
        };
        if (made != 0) return error.Unsupported;
        errdefer self.close();
        self.pixels = std.mem.readInt(u32, if (track.colors.full_range) "f420" else "y420", .big);
        const int32 = 3;
        const pixels = api.CFNumberCreate(null, int32, &@bitCast(self.pixels)) orelse return error.Unsupported;
        defer api.CFRelease(pixels);
        const wanted = self.dictionary(api.kCVPixelBufferPixelFormatTypeKey.*, pixels) orelse return error.Unsupported;
        defer api.CFRelease(wanted);
        const how = self.dictionary(api.kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder.*, api.kCFBooleanTrue.*) orelse return error.Unsupported;
        defer api.CFRelease(how);
        if (api.VTDecompressionSessionCreate(null, self.format.?, how, wanted, &.{ .call = decoded, .context = self }, &self.session) != 0) return error.Unsupported;
    }

    fn dictionary(self: *const Video, key: Ref, value: Ref) ?Ref {
        return self.api.CFDictionaryCreate(null, &.{key}, &.{value}, 1, self.api.kCFTypeDictionaryKeyCallBacks, self.api.kCFTypeDictionaryValueCallBacks);
    }

    fn close(self: *Video) void {
        if (self.session) |session| {
            self.api.VTDecompressionSessionInvalidate(session);
            self.api.CFRelease(session);
        }
        if (self.format) |format| self.api.CFRelease(format);
        self.session = null;
        self.format = null;
    }

    /// False if the packet is damaged. The pictures are there on return.
    pub fn give(self: *Video, to: *Pictures, packet: Text, ticks: i64) bool {
        const api = &self.api;
        var block: ?Ref = null;
        if (api.CMBlockBufferCreateWithMemoryBlock(null, packet.ptr, packet.len, api.kCFAllocatorNull.*, null, 0, packet.len, 0, &block) != 0) return false;
        defer api.CFRelease(block.?);
        var sample: ?Ref = null;
        const timing: Timing = .{ .duration = invalid, .shown = .{ .value = ticks }, .decoded = invalid };
        if (api.CMSampleBufferCreateReady(null, block.?, self.format.?, 1, 1, &timing, 1, &packet.len, &sample) != 0) return false;
        defer api.CFRelease(sample.?);
        // Without a flag it returns after the picture, which comes on a thread of the system.
        return api.VTDecompressionSessionDecodeFrame(self.session.?, sample.?, 0, to, null) == 0;
    }

    fn decoded(context: ?*anyopaque, to: ?*anyopaque, status: Status, _: u32, image: ?Ref, shown: Time, _: Time) callconv(.c) void {
        const self: *const Video = @ptrCast(@alignCast(context.?));
        const api = &self.api;
        const buffer = image orelse return;
        if (status != 0) return;
        const format = api.CVPixelBufferGetPixelFormatType(buffer);
        if (format != std.mem.readInt(u32, "f420", .big) and format != std.mem.readInt(u32, "y420", .big)) return;
        const read_only = 1;
        if (api.CVPixelBufferLockBaseAddress(buffer, read_only) != 0) return;
        defer _ = api.CVPixelBufferUnlockBaseAddress(buffer, read_only);
        var planes: [3]Text = undefined;
        var strides: [3]usize = undefined;
        for (&planes, &strides, 0..) |*plane, *stride, index| {
            stride.* = api.CVPixelBufferGetBytesPerRowOfPlane(buffer, index);
            const start = api.CVPixelBufferGetBaseAddressOfPlane(buffer, index) orelse return;
            plane.* = start[0 .. stride.* * api.CVPixelBufferGetHeightOfPlane(buffer, index)];
        }
        const pictures: *Pictures = @ptrCast(@alignCast(to.?));
        _ = pictures.add(shown.value, api.CVPixelBufferGetWidth(buffer), api.CVPixelBufferGetHeight(buffer), planes, strides);
    }

    pub fn drain(self: *Video, _: *Pictures) void {
        _ = self.api.VTDecompressionSessionWaitForAsynchronousFrames(self.session.?);
    }

    pub fn flush(_: *Video) void {}
};

const Description = extern struct { rate: f64, format: u32, flags: u32 = 0, packet_bytes: u32 = 0, packet_frames: u32, frame_bytes: u32 = 0, channels: u32, bits: u32 = 0, reserved: u32 = 0 };
const PacketDescription = extern struct { start: i64 = 0, frames: u32 = 0, bytes: u32 };
const Buffer = extern struct { channels: u32, bytes: u32, data: ?*const anyopaque };
const Buffers = extern struct { count: u32 = 1, first: Buffer };
const Feed = *const fn (Ref, *u32, *Buffers, ?*?*const PacketDescription, ?*anyopaque) callconv(.c) Status;

const SoundApi = struct {
    AudioConverterNew: *const fn (*const Description, *const Description, *?Ref) callconv(.c) Status,
    AudioConverterSetProperty: *const fn (Ref, u32, u32, *const anyopaque) callconv(.c) Status,
    AudioConverterFillComplexBuffer: *const fn (Ref, Feed, ?*anyopaque, *u32, *Buffers, ?*anyopaque) callconv(.c) Status,
    AudioConverterReset: *const fn (Ref) callconv(.c) Status,
    AudioConverterDispose: *const fn (Ref) callconv(.c) Status,
};

pub const Sound = struct {
    api: SoundApi,
    converter: ?Ref = null,
    channels: u32 = 0,
    rate: u32 = 0,

    pub fn load() ?Sound {
        var self: Sound = .{ .api = lookUp(SoundApi, &.{frameworks ++ "AudioToolbox.framework/AudioToolbox"}) orelse return null };
        // The first one loads the decoder from files.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const clip = Mp4.open(arena.allocator(), @embedFile("warm/aac.m4a")) catch return null;
        const track = &(clip.sound orelse return null);
        self.open(track) catch return null;
        defer {
            _ = self.api.AudioConverterDispose(self.converter.?);
            self.converter = null;
        }
        var samples: Samples = .{};
        defer samples.deinit();
        for (track.samples.items) |sample| if (!self.give(&samples, clip.packet(sample))) return null;
        return if (samples.list.items.len > 0) self else null;
    }

    pub fn open(self: *Sound, track: *const Mp4.Track) error{Unsupported}!void {
        if (track.channels == 0 or track.channels > 6) return error.Unsupported;
        self.channels = track.channels;
        self.rate = track.rate;
        const float: u32 = 1 | 8;
        const from: Description = .{ .rate = @floatFromInt(track.rate), .format = std.mem.readInt(u32, "aac ", .big), .packet_frames = 1024, .channels = track.channels };
        const to: Description = .{ .rate = from.rate, .format = std.mem.readInt(u32, "lpcm", .big), .flags = float, .packet_bytes = 4 * track.channels, .packet_frames = 1, .frame_bytes = 4 * track.channels, .channels = track.channels, .bits = 32 };
        if (self.api.AudioConverterNew(&from, &to, &self.converter) != 0) return error.Unsupported;
        const cookie = std.mem.readInt(u32, "dmgc", .big);
        const stream = streamDescriptor(track.config);
        if (self.api.AudioConverterSetProperty(self.converter.?, cookie, stream.len, &stream.bytes) != 0) return error.Unsupported;
    }

    const Stream = struct { bytes: [64 + 25]u8, len: u32 };

    /// An MPEG-4 elementary stream descriptor around the AudioSpecificConfig.
    fn streamDescriptor(config: Text) Stream {
        var self: Stream = .{ .bytes = undefined, .len = 0 };
        const size: u8 = @intCast(@min(config.len, 64));
        const aac = [_]u8{ 0x40, 0x15 } ++ @as([11]u8, @splat(0));
        for ([_]Text{ &.{ 3, 3 + 2 + 13 + 2 + size + 3, 0, 0, 0, 4, 13 + 2 + size }, &aac, &.{ 5, size }, config[0..size], &.{ 6, 1, 2 } }) |part| {
            @memcpy(self.bytes[self.len..][0..part.len], part);
            self.len += @intCast(part.len);
        }
        return self;
    }

    const Input = struct { packet: ?Text, channels: u32, description: PacketDescription };
    /// Not an error of the system: there is no more for now.
    const nothing_left = 1;

    fn feed(_: Ref, packets: *u32, buffers: *Buffers, description: ?*?*const PacketDescription, context: ?*anyopaque) callconv(.c) Status {
        const input: *Input = @ptrCast(@alignCast(context.?));
        const packet = input.packet orelse {
            packets.* = 0;
            return nothing_left;
        };
        input.packet = null;
        packets.* = 1;
        input.description = .{ .bytes = @intCast(packet.len) };
        buffers.* = .{ .first = .{ .channels = input.channels, .bytes = @intCast(packet.len), .data = packet.ptr } };
        if (description) |out| out.* = &input.description;
        return 0;
    }

    /// False if the packet is damaged.
    pub fn give(self: *Sound, to: *Samples, packet: Text) bool {
        to.channels = self.channels;
        to.rate = self.rate;
        var input: Input = .{ .packet = packet, .channels = self.channels, .description = undefined };
        while (true) {
            var out: [2048 * 6]f32 = undefined;
            defer std.crypto.secureZero(f32, &out);
            var frames: u32 = 2048;
            var buffers: Buffers = .{ .first = .{ .channels = self.channels, .bytes = frames * self.channels * 4, .data = &out } };
            const status = self.api.AudioConverterFillComplexBuffer(self.converter.?, feed, &input, &frames, &buffers, null);
            if (status != 0 and status != nothing_left or frames > 2048) return false;
            const samples = out[0 .. frames * self.channels];
            self.reorder(samples);
            if (!to.add(samples)) return false;
            if (status == nothing_left or frames == 0) return true;
        }
    }

    /// AAC begins with the centre, and the mixer with left and right.
    fn reorder(self: *const Sound, samples: []f32) void {
        const order: []const usize = switch (self.channels) {
            3 => &.{ 1, 2, 0 },
            4 => &.{ 1, 2, 0, 3 },
            5 => &.{ 1, 2, 0, 3, 4 },
            6 => &.{ 1, 2, 0, 5, 3, 4 },
            else => return,
        };
        var at: usize = 0;
        while (at < samples.len) : (at += self.channels) {
            var old: [6]f32 = undefined;
            const frame = samples[at..][0..order.len];
            @memcpy(old[0..frame.len], frame);
            for (order, frame) |from, *sample| sample.* = old[from];
        }
    }

    pub fn flush(self: *Sound) void {
        _ = self.api.AudioConverterReset(self.converter.?);
    }
};
