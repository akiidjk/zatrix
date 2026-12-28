//! `zatrix-rtc-peer <protocol version> <shared memory>`, and `zatrix-rtc-sfu` too: the two differ only in
//! the adapter that they are linked with. Secrets come over standard input, as others can see arguments.
//!
//! Ends with 0 once Zatrix is gone, 2 for wrong arguments, 3 without shared memory, 4 after a message
//! that is damaged, and 5 if the adapter does not start.
const std = @import("std");
const c = @import("rtc_adapter");
const FrameMailbox = @import("FrameMailbox.zig");
const Protocol = @import("Protocol.zig");
const RtcHelperHost = @import("RtcHelperHost.zig");

/// Too large for the stack.
var host: RtcHelperHost = undefined;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    if (args.len != 3) return 2;
    if ((std.fmt.parseInt(u32, args[1], 10) catch return 2) != Protocol.version) return 2;
    const memory = RtcHelperHost.mapFrames(args[2]) catch return 3;
    var output = std.Io.File.stdout().writerStreaming(io, &.{});
    host = .{ .io = io, .output = &output.interface, .mailboxes = FrameMailbox.initShared(memory) };
    host.sayHello();
    const callbacks = host.host();
    var adapter = std.mem.zeroes(c.zrtc_adapter);
    if (!c.zrtc_adapter_create(&callbacks, &adapter)) return 5;
    defer if (adapter.destroy) |destroy| destroy(adapter.ctx);
    host.run(.stdin(), &adapter) catch return 4;
    return 0;
}
