//! The microphones, speakers and cameras of this computer, and which of them the user wants.
const std = @import("std");
const MediaEngine = @import("MediaEngine.zig");
const Devices = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;
const Kind = MediaEngine.DeviceKind;

/// The name of a device for the system. Empty for the default one. Is saved with the settings.
pub const Id = struct {
    pub const max = 256;

    bytes: [max]u8 = @splat(0),
    len: u16 = 0,

    /// Null if it is too long to keep.
    pub fn init(id: Text) ?Id {
        if (id.len > max) return null;
        var self: Id = .{ .len = @intCast(id.len) };
        @memcpy(self.bytes[0..id.len], id);
        return self;
    }

    pub fn text(self: *const Id) Text {
        return self.bytes[0..self.len];
    }

    pub fn jsonStringify(self: Id, json: anytype) !void {
        try json.write(self.text());
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) std.json.ParseFromValueError!Id {
        if (value != .string) return error.UnexpectedToken;
        return init(value.string) orelse error.LengthMismatch;
    }
};

arena: std.heap.ArenaAllocator = .init(gpa),
list: []const MediaEngine.Device = &.{},
/// The engine has answered once.
is_known: bool = false,

pub fn deinit(self: *Devices) void {
    self.arena.deinit();
    self.* = .{};
}

/// Copies `devices`. Without memory the old list stays.
pub fn update(self: *Devices, devices: []const MediaEngine.Device) void {
    var next: std.heap.ArenaAllocator = .init(gpa);
    const list = @import("../client/Action.zig").clone(next.allocator(), devices) catch return next.deinit();
    self.arena.deinit();
    self.* = .{ .arena = next, .list = list, .is_known = true };
}

pub fn remove(self: *Devices, kind: Kind, id: Text) void {
    const list = self.arena.allocator().alloc(MediaEngine.Device, self.list.len) catch return;
    var kept: usize = 0;
    for (self.list) |device| {
        if (device.kind == kind and std.mem.eql(u8, device.id, id)) continue;
        list[kept] = device;
        kept += 1;
    }
    self.list = list[0..kept];
}

pub fn has(self: *const Devices, kind: Kind) bool {
    return for (self.list) |device| {
        if (device.kind == kind) break true;
    } else false;
}

pub fn find(self: *const Devices, kind: Kind, id: Text) ?MediaEngine.Device {
    return for (self.list) |device| {
        if (device.kind == kind and std.mem.eql(u8, device.id, id)) break device;
    } else null;
}

/// What to ask the engine for: the wish of the user while it is plugged in, or else the default.
/// The wish stays, so the device is used again when it comes back.
pub fn effective(self: *const Devices, kind: Kind, wanted: Text) Text {
    return if (wanted.len > 0 and self.find(kind, wanted) != null) wanted else "";
}
