//! The decoders of Windows, for `Mp4Video.zig` and `Mp4Sound.zig`. Nothing is linked: editions without
//! Media Foundation have no decoder.
//!
//! They are made from their own libraries, as the registry, which knows them all, is closed to the
//! helper. The source reader of the system does not work there either: its threads start without any
//! rights. `load` decodes a clip of our own, so that all they need is there before the sandbox closes.
const std = @import("std");
const Mp4 = @import("Mp4.zig");
const Pictures = @import("Mp4Video.zig").Pictures;
const Samples = @import("Mp4Sound.zig").Samples;
const Text = []const u8;
const gpa = std.heap.c_allocator;

const Result = i32;
const Guid = extern struct {
    a: u32,
    b: u16,
    c: u16,
    d: [8]u8,

    /// Of a type of media, which begins with a number.
    fn media(number: u32) Guid {
        return .{ .a = number, .b = 0, .c = 0x10, .d = .{ 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 } };
    }
};

fn failed(result: Result) bool {
    return result < 0;
}

fn code(comptime value: u32) Result {
    return @bitCast(value);
}
const stream_change = code(0xc00d6d61);
const need_more_input = code(0xc00d6d72);

/// Any COM object. The numbers are places in the tables of its interface.
const Object = extern struct {
    methods: [*]const *const anyopaque,

    fn method(self: *Object, comptime index: usize, comptime Arguments: []const type) *const Method(Arguments) {
        return @ptrCast(@alignCast(self.methods[index]));
    }

    fn Method(comptime Arguments: []const type) type {
        return switch (Arguments.len) {
            0 => fn (*Object) callconv(.winapi) Result,
            1 => fn (*Object, Arguments[0]) callconv(.winapi) Result,
            2 => fn (*Object, Arguments[0], Arguments[1]) callconv(.winapi) Result,
            3 => fn (*Object, Arguments[0], Arguments[1], Arguments[2]) callconv(.winapi) Result,
            4 => fn (*Object, Arguments[0], Arguments[1], Arguments[2], Arguments[3]) callconv(.winapi) Result,
            else => comptime unreachable,
        };
    }

    fn release(self: *Object) void {
        _ = self.method(2, &.{})(self);
    }

    // IMFAttributes, of which types and samples are kinds.
    fn number(self: *Object, key: *const Guid) ?u32 {
        var value: u32 = 0;
        return if (failed(self.method(7, &.{ *const Guid, *u32 })(self, key, &value))) null else value;
    }
    fn long(self: *Object, key: *const Guid) ?u64 {
        var value: u64 = 0;
        return if (failed(self.method(8, &.{ *const Guid, *u64 })(self, key, &value))) null else value;
    }
    fn guid(self: *Object, key: *const Guid) ?Guid {
        var value: Guid = undefined;
        return if (failed(self.method(10, &.{ *const Guid, *Guid })(self, key, &value))) null else value;
    }
    fn blob(self: *Object, key: *const Guid, out: []u8) ?usize {
        var len: u32 = 0;
        return if (failed(self.method(15, &.{ *const Guid, [*]u8, u32, *u32 })(self, key, out.ptr, @intCast(out.len), &len))) null else len;
    }
    fn setNumber(self: *Object, key: *const Guid, value: u32) Result {
        return self.method(21, &.{ *const Guid, u32 })(self, key, value);
    }
    fn setLong(self: *Object, key: *const Guid, value: u64) Result {
        return self.method(22, &.{ *const Guid, u64 })(self, key, value);
    }
    fn setGuid(self: *Object, key: *const Guid, value: *const Guid) Result {
        return self.method(24, &.{ *const Guid, *const Guid })(self, key, value);
    }
    fn setBlob(self: *Object, key: *const Guid, value: Text) Result {
        return self.method(26, &.{ *const Guid, [*]const u8, u32 })(self, key, value.ptr, @intCast(value.len));
    }
};

const major_type: Guid = .{ .a = 0x48eba18e, .b = 0xf8c9, .c = 0x4687, .d = .{ 0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f } };
const subtype: Guid = .{ .a = 0xf7e34c9a, .b = 0x42e8, .c = 0x4714, .d = .{ 0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5 } };
const frame_size: Guid = .{ .a = 0x1652c33d, .b = 0xd6b2, .c = 0x4012, .d = .{ 0xb8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xa3, 0x7d } };
const default_stride: Guid = .{ .a = 0x644b4e48, .b = 0x1e02, .c = 0x4516, .d = .{ 0xb0, 0xeb, 0xc0, 0x1c, 0xa9, 0xd4, 0x9a, 0xc6 } };
const display_aperture: Guid = .{ .a = 0xd7388766, .b = 0x18fe, .c = 0x48c6, .d = .{ 0xa1, 0x77, 0xee, 0x89, 0x48, 0x67, 0xc8, 0xc4 } };
const interlace_mode: Guid = .{ .a = 0xe2724bb8, .b = 0xe676, .c = 0x4806, .d = .{ 0xb4, 0xb2, 0xa8, 0xd6, 0xef, 0xb4, 0x4c, 0xcd } };
const sound_channels: Guid = .{ .a = 0x37e48bf5, .b = 0x645e, .c = 0x4c5b, .d = .{ 0x89, 0xde, 0xad, 0xa9, 0xe2, 0x9b, 0x69, 0x6a } };
const sound_rate: Guid = .{ .a = 0x5faeeae7, .b = 0x0290, .c = 0x4c31, .d = .{ 0x9e, 0x8a, 0xc5, 0x34, 0xf6, 0x8d, 0x9d, 0xba } };
const sound_bits: Guid = .{ .a = 0xf2deb57f, .b = 0x40fa, .c = 0x4764, .d = .{ 0xaa, 0x33, 0xed, 0x4f, 0x2d, 0x1f, 0xf6, 0x69 } };
const user_data: Guid = .{ .a = 0xb6bc765f, .b = 0x4c3b, .c = 0x40a4, .d = .{ 0xbd, 0x51, 0x25, 0x35, 0xb6, 0x6f, 0xe0, 0x9d } };
const type_video: Guid = .media(std.mem.readInt(u32, "vids", .little));
const type_sound: Guid = .media(std.mem.readInt(u32, "auds", .little));
const type_h264: Guid = .media(std.mem.readInt(u32, "H264", .little));
const type_aac: Guid = .media(0x1610);
/// Three planes, with four pixels to a pair of chroma samples.
const type_planes: Guid = .media(std.mem.readInt(u32, "IYUV", .little));
const type_float: Guid = .media(3);

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;

const Library = struct {
    handle: *anyopaque,

    /// Only from the folder of the system.
    fn open(comptime name: Text) ?Library {
        const system_folder = 0x800;
        return .{ .handle = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral(name), null, system_folder) orelse return null };
    }

    fn get(self: Library, T: type, name: [*:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(self.handle, name) orelse return null));
    }
};

const Transform = struct {
    object: *Object,
    makeSample: *const fn (*?*Object) callconv(.winapi) Result,
    makeBuffer: *const fn (u32, *?*Object) callconv(.winapi) Result,
    makeType: *const fn (*?*Object) callconv(.winapi) Result,
    wanted: Guid,
    /// Its output goes into this. The decoder for video leaves a sample as it is that already has a
    /// picture, so each gets a new one.
    sample: ?*Object = null,
    sample_size: u32 = 0,
    is_used: bool = false,
    /// The kind of its output now.
    output: ?*Object = null,

    const flush_message = 0;
    const drain_message = 1;
    const begin_message = 0x10000000;
    const start_message = 0x10000003;

    fn load(comptime library: Text, class: Guid, wanted: Guid) ?Transform {
        const platform = Library.open("mfplat.dll") orelse return null;
        const startup = platform.get(*const fn (u32, u32) callconv(.winapi) Result, "MFStartup") orelse return null;
        const version = 0x20070;
        const no_sockets = 1;
        if (failed(startup(version, no_sockets))) return null;
        const decoder = Library.open(library) orelse return null;
        const classOf = decoder.get(*const fn (*const Guid, *const Guid, *?*Object) callconv(.winapi) Result, "DllGetClassObject") orelse return null;
        const class_factory: Guid = .{ .a = 1, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };
        const transform: Guid = .{ .a = 0xbf94c121, .b = 0x5b05, .c = 0x4e6f, .d = .{ 0x80, 0x00, 0xba, 0x59, 0x89, 0x61, 0x41, 0x4d } };
        var factory: ?*Object = null;
        if (failed(classOf(&class, &class_factory, &factory))) return null;
        defer factory.?.release();
        var object: ?*Object = null;
        if (failed(factory.?.method(3, &.{ ?*Object, *const Guid, *?*Object })(factory.?, null, &transform, &object))) return null;
        return .{
            .object = object.?,
            .makeSample = platform.get(@FieldType(Transform, "makeSample"), "MFCreateSample") orelse return null,
            .makeBuffer = platform.get(@FieldType(Transform, "makeBuffer"), "MFCreateMemoryBuffer") orelse return null,
            .makeType = platform.get(@FieldType(Transform, "makeType"), "MFCreateMediaType") orelse return null,
            .wanted = wanted,
        };
    }

    fn setInput(self: *Transform, kind: *Object) error{Unsupported}!void {
        if (failed(self.object.method(15, &.{ u32, *Object, u32 })(self.object, 0, kind, 0))) return error.Unsupported;
        try self.chooseOutput();
        self.tell(begin_message);
        self.tell(start_message);
    }

    fn chooseOutput(self: *Transform) error{Unsupported}!void {
        if (self.output) |old| old.release();
        self.output = null;
        if (self.sample) |old| old.release();
        self.sample = null;
        for (0..32) |index| {
            var offered: ?*Object = null;
            if (failed(self.object.method(14, &.{ u32, u32, *?*Object })(self.object, 0, @intCast(index), &offered))) break;
            const kind = offered.?;
            if (kind.guid(&subtype)) |known| if (std.meta.eql(known, self.wanted) and !failed(self.object.method(16, &.{ u32, *Object, u32 })(self.object, 0, kind, 0))) {
                self.output = kind;
                break;
            };
            kind.release();
        }
        if (self.output == null) return error.Unsupported;
        const Info = extern struct { flags: u32, size: u32, alignment: u32 };
        var info: Info = undefined;
        if (failed(self.object.method(7, &.{ u32, *Info })(self.object, 0, &info))) return error.Unsupported;
        // More than any picture that is let through.
        if (info.size > 64 << 20) return error.Unsupported;
        self.sample_size = @max(info.size, 1 << 16);
        try self.renewSample();
    }

    fn renewSample(self: *Transform) error{Unsupported}!void {
        if (self.sample) |old| old.release();
        self.sample = self.newSample(self.sample_size);
        self.is_used = false;
        if (self.sample == null) return error.Unsupported;
    }

    fn newSample(self: *const Transform, size: u32) ?*Object {
        var buffer: ?*Object = null;
        if (failed(self.makeBuffer(size, &buffer))) return null;
        defer buffer.?.release();
        var sample: ?*Object = null;
        if (failed(self.makeSample(&sample))) return null;
        if (!failed(sample.?.method(42, &.{*Object})(sample.?, buffer.?))) return sample;
        sample.?.release();
        return null;
    }

    fn tell(self: *const Transform, message: u32) void {
        _ = self.object.method(23, &.{ u32, usize })(self.object, message, 0);
    }

    fn give(self: *const Transform, parts: []const Text, ticks: i64) bool {
        var size: usize = 0;
        for (parts) |part| size += part.len;
        const sample = self.newSample(std.math.cast(u32, size) orelse return false) orelse return false;
        defer sample.release();
        var mapped = Mapped.open(sample) orelse return false;
        var at: usize = 0;
        for (parts) |part| {
            @memcpy(mapped.bytes[at..][0..part.len], part);
            at += part.len;
        }
        _ = mapped.buffer.method(6, &.{u32})(mapped.buffer, @intCast(size));
        mapped.close();
        _ = sample.method(36, &.{i64})(sample, ticks);
        return !failed(self.object.method(24, &.{ u32, *Object, u32 })(self.object, 0, sample, 0));
    }

    /// What it has ready, until the next call. Null if it needs another packet.
    fn take(self: *Transform) error{Failed}!?*Object {
        if (self.is_used) self.renewSample() catch return error.Failed;
        for (0..4) |_| {
            const Output = extern struct { stream: u32 = 0, sample: ?*Object, status: u32 = 0, events: ?*Object = null };
            var output: Output = .{ .sample = self.sample };
            var status: u32 = 0;
            const result = self.object.method(25, &.{ u32, u32, *Output, *u32 })(self.object, 0, 1, &output, &status);
            if (output.events) |events| events.release();
            if (result == need_more_input) return null;
            if (result == stream_change) {
                self.chooseOutput() catch return error.Failed;
                continue;
            }
            if (failed(result)) return error.Failed;
            self.is_used = true;
            return self.sample.?;
        }
        return error.Failed;
    }

    /// Ready for another file.
    fn reset(self: *Transform) void {
        self.tell(flush_message);
        self.tell(start_message);
    }
};

/// The memory of a sample.
const Mapped = struct {
    buffer: *Object,
    /// All of it, as nothing says its size before it is written.
    bytes: []u8,
    used: usize,

    fn open(sample: *Object) ?Mapped {
        var buffer: ?*Object = null;
        if (failed(sample.method(40, &.{ u32, *?*Object })(sample, 0, &buffer))) return null;
        var bytes: ?[*]u8 = null;
        var max: u32 = 0;
        var used: u32 = 0;
        if (failed(buffer.?.method(3, &.{ *?[*]u8, *u32, *u32 })(buffer.?, &bytes, &max, &used)) or bytes == null) {
            buffer.?.release();
            return null;
        }
        return .{ .buffer = buffer.?, .bytes = bytes.?[0..max], .used = @min(used, max) };
    }

    fn close(self: *Mapped) void {
        _ = self.buffer.method(4, &.{})(self.buffer);
        self.buffer.release();
    }
};

pub const Video = struct {
    transform: Transform,
    /// The parameter sets, each with a start code. They go before each key packet and after a jump.
    head: std.ArrayList(u8) = .empty,
    unit_header: usize = 4,
    fresh: bool = true,

    pub fn load() ?Video {
        const class: Guid = .{ .a = 0x62ce7e72, .b = 0x4c71, .c = 0x4d20, .d = .{ 0xb1, 0x5d, 0x45, 0x28, 0x31, 0xa8, 0x7d, 0x9d } };
        var self: Video = .{ .transform = Transform.load("msmpeg2vdec.dll", class, type_planes) orelse return null };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const clip = Mp4.open(arena.allocator(), @embedFile("warm/h264.mp4")) catch return null;
        const track = &(clip.video orelse return null);
        self.open(track) catch return null;
        var pictures: Pictures = .{};
        defer pictures.deinit();
        for (track.samples.items) |sample| if (!self.give(&pictures, clip.packet(sample), 0)) return null;
        self.drain(&pictures);
        self.flush();
        return if (pictures.list.items.len > 0) self else null;
    }

    pub fn open(self: *Video, track: *const Mp4.Track) error{Unsupported}!void {
        // The decoder for HEVC is an app of the store, which the helper cannot load.
        if (track.codec != .h264) return error.Unsupported;
        self.unit_header = Mp4.unitHeader(track);
        self.head.clearRetainingCapacity();
        var parameters: Mp4.Parameters = .of(track);
        while (parameters.next()) |unit| {
            self.head.appendSlice(gpa, &start_code) catch return error.Unsupported;
            self.head.appendSlice(gpa, unit) catch return error.Unsupported;
        }
        var made: ?*Object = null;
        if (failed(self.transform.makeType(&made))) return error.Unsupported;
        const kind = made.?;
        defer kind.release();
        const mixed_interlace = 7;
        for ([_]Result{
            kind.setGuid(&major_type, &type_video),
            kind.setGuid(&subtype, &type_h264),
            kind.setLong(&frame_size, @as(u64, track.width) << 32 | track.height),
            kind.setNumber(&interlace_mode, mixed_interlace),
        }) |result| if (failed(result)) return error.Unsupported;
        try self.transform.setInput(kind);
        self.fresh = true;
    }

    const start_code = [_]u8{ 0, 0, 0, 1 };

    /// False if the packet is damaged. Some pictures only come with later packets.
    pub fn give(self: *Video, to: *Pictures, packet: Text, ticks: i64) bool {
        // Units with their length become units with a start code.
        var parts: [2 * 256 + 1]Text = undefined;
        var count: usize = 0;
        var at: usize = 0;
        var holds_key = false;
        while (at + self.unit_header < packet.len) {
            var size: usize = 0;
            for (packet[at..][0..self.unit_header]) |byte| size = size << 8 | byte;
            at += self.unit_header;
            if (size > packet.len - at) return false;
            defer at += size;
            if (size == 0) continue;
            if (count + 2 >= parts.len) return false;
            if (packet[at] & 31 == 5) holds_key = true;
            parts[1 + count] = &start_code;
            parts[1 + count + 1] = packet[at..][0..size];
            count += 2;
        }
        if (count == 0) return false;
        parts[0] = self.head.items;
        const with_head = holds_key or self.fresh;
        self.fresh = false;
        if (!self.transform.give(parts[if (with_head) 0 else 1 .. 1 + count], ticks)) return false;
        return self.takeAll(to);
    }

    fn takeAll(self: *Video, to: *Pictures) bool {
        while (self.transform.take() catch return false) |sample| {
            var ticks: i64 = 0;
            if (failed(sample.method(35, &.{*i64})(sample, &ticks))) return false;
            var mapped = Mapped.open(sample) orelse return false;
            defer mapped.close();
            if (!self.add(to, ticks, mapped.bytes[0..mapped.used])) return false;
        }
        return true;
    }

    fn add(self: *const Video, to: *Pictures, ticks: i64, bytes: Text) bool {
        const kind = self.transform.output.?;
        const size = kind.long(&frame_size) orelse return false;
        const stored_width: usize = @intCast(size >> 32);
        const stored_height: usize = @truncate(size & std.math.maxInt(u32));
        const stride: usize = kind.number(&default_stride) orelse stored_width;
        const half_stride = stride / 2;
        const max = 1 << 14;
        // One whose first line is the last has a negative stride.
        if (stride < stored_width or stride > max or stored_height > max) return false;
        const luma = stride * stored_height;
        const chroma = half_stride * ((stored_height + 1) / 2);
        if (bytes.len < luma + 2 * chroma) return false;
        var left: usize = 0;
        var top: usize = 0;
        var width = stored_width;
        var height = stored_height;
        // A fraction and the whole number of both offsets, and the size.
        var area: [16]u8 = undefined;
        if (kind.blob(&display_aperture, &area) == area.len) {
            left = std.mem.readInt(u16, area[2..4], .little);
            top = std.mem.readInt(u16, area[6..8], .little);
            width = std.mem.readInt(u32, area[8..12], .little);
            height = std.mem.readInt(u32, area[12..16], .little);
        }
        if (left > stored_width or top > stored_height or width > stored_width - left or height > stored_height - top) return false;
        const planes = [3]Text{
            bytes[0..luma][top * stride + left ..],
            bytes[luma..][0..chroma][top / 2 * half_stride + left / 2 ..],
            bytes[luma + chroma ..][0..chroma][top / 2 * half_stride + left / 2 ..],
        };
        return to.add(ticks, width, height, planes, .{ stride, half_stride, half_stride });
    }

    pub fn drain(self: *Video, to: *Pictures) void {
        self.transform.tell(Transform.drain_message);
        _ = self.takeAll(to);
    }

    pub fn flush(self: *Video) void {
        self.transform.reset();
        self.fresh = true;
    }
};

pub const Sound = struct {
    transform: Transform,

    pub fn load() ?Sound {
        const class: Guid = .{ .a = 0x32d186a7, .b = 0x218f, .c = 0x4c75, .d = .{ 0x88, 0x76, 0xdd, 0x77, 0x27, 0x3a, 0x89, 0x99 } };
        var self: Sound = .{ .transform = Transform.load("msauddecmft.dll", class, type_float) orelse return null };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const clip = Mp4.open(arena.allocator(), @embedFile("warm/aac.m4a")) catch return null;
        const track = &(clip.sound orelse return null);
        self.open(track) catch return null;
        var samples: Samples = .{};
        defer samples.deinit();
        for (track.samples.items) |sample| if (!self.give(&samples, clip.packet(sample))) return null;
        self.flush();
        return if (samples.list.items.len > 0) self else null;
    }

    pub fn open(self: *Sound, track: *const Mp4.Track) error{Unsupported}!void {
        if (track.channels == 0 or track.channels > 6) return error.Unsupported;
        var made: ?*Object = null;
        if (failed(self.transform.makeType(&made))) return error.Unsupported;
        const kind = made.?;
        defer kind.release();
        // Raw packets of an unknown profile, and then the AudioSpecificConfig.
        var data: [12 + 64]u8 = @splat(0);
        data[2] = 0xfe;
        const config = track.config[0..@min(track.config.len, 64)];
        @memcpy(data[12..][0..config.len], config);
        for ([_]Result{
            kind.setGuid(&major_type, &type_sound),
            kind.setGuid(&subtype, &type_aac),
            kind.setNumber(&sound_channels, track.channels),
            kind.setNumber(&sound_rate, track.rate),
            kind.setNumber(&sound_bits, 16),
            kind.setBlob(&user_data, data[0 .. 12 + config.len]),
        }) |result| if (failed(result)) return error.Unsupported;
        try self.transform.setInput(kind);
    }

    /// False if the packet is damaged.
    pub fn give(self: *Sound, to: *Samples, packet: Text) bool {
        if (!self.transform.give(&.{packet}, 0)) return false;
        while (self.transform.take() catch return false) |sample| {
            const kind = self.transform.output.?;
            to.channels = kind.number(&sound_channels) orelse return false;
            to.rate = kind.number(&sound_rate) orelse return false;
            var mapped = Mapped.open(sample) orelse return false;
            defer mapped.close();
            defer std.crypto.secureZero(u8, mapped.bytes);
            for (std.mem.bytesAsSlice(f32, mapped.bytes[0 .. mapped.used / 4 * 4])) |value| if (!to.add(&.{value})) return false;
        }
        return true;
    }

    pub fn flush(self: *Sound) void {
        self.transform.reset();
    }
};
