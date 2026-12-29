//! Loads the decoders of macOS, enters the sandbox as the helper does, and tries one of its `attempts`:
//! 0 if it could, 1 if not. For the test in `sandbox.zig`, which gives the number of the case and the
//! path of a socket.
const std = @import("std");
const sandbox = @import("sandbox.zig");
const decoders = @import("VideoToolbox.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const case = sandbox.attempts[try std.fmt.parseInt(usize, args[1], 10)];
    if (args[2].len >= sandbox.service.path.len) return error.NameTooLong;
    @memcpy(sandbox.service.path[0..args[2].len], args[2]);
    // What these keep open must not let more in.
    if (decoders.Video.load() == null or decoders.Sound.load() == null) std.process.exit(3);
    sandbox.enter(.strict) catch std.process.exit(3);
    std.c._exit(if (case.act()) 0 else 1);
}
