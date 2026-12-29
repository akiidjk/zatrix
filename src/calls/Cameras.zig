//! The cameras of V4L2, found without turning one on.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Cameras = @This();
const Text = []const u8;

pub const Camera = struct {
    id_buffer: [256]u8 = undefined,
    id_len: usize = 0,
    name_buffer: [32]u8 = undefined,
    name_len: usize = 0,

    /// A path to give to the system.
    pub fn id(self: *const Camera) Text {
        return self.id_buffer[0..self.id_len];
    }

    pub fn name(self: *const Camera) Text {
        return self.name_buffer[0..self.name_len];
    }
};

/// `struct v4l2_capability`.
pub const Capability = extern struct {
    driver: [16]u8,
    card: [32]u8,
    bus_info: [32]u8,
    version: u32,
    /// Of all nodes of the device together.
    capabilities: u32,
    /// Of this node.
    device_caps: u32,
    reserved: [3]u32,

    pub const video_capture = 0x0000_0001;
    pub const video_capture_mplane = 0x0000_1000;
    pub const has_device_caps = 0x8000_0000;
};

/// `struct v4l2_fmtdesc`.
pub const FormatDesc = extern struct {
    index: u32,
    type: u32,
    flags: u32,
    description: [32]u8,
    pixelformat: u32,
    reserved: [4]u32,

    pub const video_capture: u32 = 1;
    pub const mjpeg: u32 = 0x4750_4a4d;
};

const query_capability = 0x8068_5600;
const enum_format = 0xc040_5602;

comptime {
    std.debug.assert(@sizeOf(Capability) == 104);
    std.debug.assert(@sizeOf(FormatDesc) == 64);
}

/// Whether the camera offers Motion-JPEG frames, checked without starting capture.
pub fn supportsMjpeg(path: [*:0]const u8) bool {
    if (builtin.os.tag != .linux) return false;
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return false;
    const handle: linux.fd_t = @intCast(opened);
    defer _ = linux.close(handle);
    var index: u32 = 0;
    while (index < 64) : (index += 1) {
        var desc = std.mem.zeroes(FormatDesc);
        desc.index = index;
        desc.type = FormatDesc.video_capture;
        if (linux.errno(linux.ioctl(handle, enum_format, @intFromPtr(&desc))) != .SUCCESS) break;
        if (desc.pixelformat == FormatDesc.mjpeg) return true;
    }
    return false;
}

/// A camera has more nodes than the one with its pictures, such as one for metadata.
pub fn isCamera(found: Capability) bool {
    const caps = if (found.capabilities & Capability.has_device_caps != 0) found.device_caps else found.capabilities;
    return caps & (Capability.video_capture | Capability.video_capture_mplane) != 0;
}

const max_nodes = 64;

index: usize = 0,

/// The first one is the default.
pub fn next(self: *Cameras, io: std.Io) ?Camera {
    if (builtin.os.tag != .linux) return null;
    while (self.index < max_nodes) {
        var buffer: [16]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "/dev/video{d}", .{self.index}, 0) catch unreachable;
        self.index += 1;
        const found = query(path) orelse continue;
        if (!isCamera(found)) continue;
        var camera: Camera = .{};
        const id = stableName(io, path, &camera.id_buffer) orelse id: {
            @memcpy(camera.id_buffer[0..path.len], path);
            break :id camera.id_buffer[0..path.len];
        };
        camera.id_len = id.len;
        const name = nameOf(&found.card);
        @memcpy(camera.name_buffer[0..name.len], name);
        camera.name_len = name.len;
        return camera;
    }
    return null;
}

/// Many cameras say their name twice, and the second one is cut off.
fn nameOf(card: *const [32]u8) Text {
    const text = std.mem.sliceTo(card, 0);
    const at = std.mem.find(u8, text, ": ") orelse return text;
    return if (std.mem.startsWith(u8, text[0..at], text[at + 2 ..])) text[0..at] else text;
}

fn query(path: [*:0]const u8) ?Capability {
    // Only streaming turns a camera on.
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const handle: linux.fd_t = @intCast(opened);
    defer _ = linux.close(handle);
    var found = std.mem.zeroes(Capability);
    return if (linux.errno(linux.ioctl(handle, query_capability, @intFromPtr(&found))) == .SUCCESS) found else null;
}

/// udev names a camera by what it is. The numbers change with the order in which they are plugged in.
fn stableName(io: std.Io, path: Text, out: []u8) ?Text {
    const folder = "/dev/v4l/by-id";
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = dir.readLink(io, entry.name, &target) catch continue;
        // The link is `../../video0`.
        if (!std.mem.eql(u8, std.fs.path.basename(target[0..n]), std.fs.path.basename(path))) continue;
        return std.fmt.bufPrint(out, folder ++ "/{s}", .{entry.name}) catch null;
    }
    return null;
}

test "only the node with the pictures of a camera counts" {
    var found = std.mem.zeroes(Capability);
    // What a webcam says for its first node and for the one with metadata.
    found.capabilities = 0x84a0_0001;
    found.device_caps = 0x0420_0001;
    try std.testing.expect(isCamera(found));
    found.device_caps = 0x04a0_0000;
    try std.testing.expect(!isCamera(found));
    // An old driver does not tell them apart.
    found.capabilities = 0x0400_0001;
    try std.testing.expect(isCamera(found));
    found.capabilities = 0x0400_0002;
    try std.testing.expect(!isCamera(found));
}

test "a name that a camera says twice is shown once" {
    const Case = struct { Text, Text };
    for ([_]Case{ .{ "Some Webcam: Some Web", "Some Webcam" }, .{ "Capture: HDMI", "Capture: HDMI" }, .{ "Webcam", "Webcam" } }) |case| {
        var card: [32]u8 = @splat(0);
        @memcpy(card[0..case[0].len], case[0]);
        try std.testing.expectEqualStrings(case[1], nameOf(&card));
    }
}
