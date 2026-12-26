//! The process that decodes the pictures of a video, and all it says to the app. The one for its sound
//! is in `SoundHelper.zig`, and both speak the same way.
const std = @import("std");
const builtin = @import("builtin");
const sandbox = @import("sandbox.zig");
const SoundHelper = @import("SoundHelper.zig");
const System = if (builtin.os.tag == .linux) @import("SystemVideo.zig") else @import("Mp4Video.zig");

/// The value of `Request.next`.
pub const Want = packed struct(u64) {
    clock_ms: u32,
    /// The picture fits into this.
    width: u16,
    height: u16,
};

pub const Request = struct {
    kind: enum(u8) {
        next = 1,
        /// The value is a time in milliseconds.
        seek,
    },
    value: u64 = 0,

    pub fn write(self: Request, to: sandbox.Handle) !void {
        return SoundHelper.writeMessage(to, @backingInt(self.kind), self.value);
    }
};

pub const Reply = struct {
    kind: enum(u8) {
        /// The value is the length in milliseconds, or 0 if unknown.
        opened = 1,
        /// There is no video that this can decode and show in its colours.
        unsupported,
        /// The value is its time in milliseconds. `Size` and the pixels follow.
        picture,
        /// It is still at work, so the app can ask for something else.
        more,
        /// Nothing is left. The value is where the last picture ends.
        end,
        sought,
    },
    value: u64 = 0,

    pub fn read(from: sandbox.Handle) error{ Closed, Invalid }!Reply {
        return SoundHelper.readMessage(Reply, from);
    }

    fn write(self: Reply, to: sandbox.Handle) !void {
        return SoundHelper.writeMessage(to, @backingInt(self.kind), self.value);
    }
};

pub const Size = extern struct { width: u32, height: u32 };

/// All of the helper, until the app closes its side.
pub fn serve() !void {
    // Files of the system can only be opened before.
    const system = System.load();
    try sandbox.enter(if (builtin.os.tag == .linux) .system_decoder else .strict);
    const in = sandbox.stdin();
    const out = sandbox.stdout();
    const bytes = try SoundHelper.readClip(std.heap.c_allocator);
    defer std.crypto.secureZero(u8, bytes);
    const video = (system orelse return Reply.write(.{ .kind = .unsupported }, out)).open(bytes) catch return Reply.write(.{ .kind = .unsupported }, out);
    defer video.close();
    try Reply.write(.{ .kind = .opened, .value = video.length() }, out);
    while (true) {
        const request = try SoundHelper.readMessage(Request, in);
        switch (request.kind) {
            .seek => {
                video.seek(request.value);
                try Reply.write(.{ .kind = .sought }, out);
            },
            .next => {
                const want: Want = @bitCast(request.value);
                switch (video.next(.{ .clock_ms = want.clock_ms, .width = want.width, .height = want.height })) {
                    .picture => |picture| {
                        try Reply.write(.{ .kind = .picture, .value = picture.ms }, out);
                        const size: Size = .{ .width = picture.width, .height = picture.height };
                        try sandbox.writeAll(out, std.mem.asBytes(&size));
                        try sandbox.writeAll(out, picture.bgra);
                    },
                    .more => try Reply.write(.{ .kind = .more }, out),
                    .end => |ms| try Reply.write(.{ .kind = .end, .value = ms }, out),
                }
            },
        }
    }
}
