//! Drives the Linux notification adapter against the fake server of `notify_test.sh`.
const std = @import("std");
const Notify = @import("notify.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // A real notification server must never see this text.
    if (!std.mem.eql(u8, init.environ_map.get("ZATRIX_NOTIFY_ISOLATED") orelse "", "1")) return error.NotIsolated;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const notify = Notify.platform(true);

    if (args.len > 1) {
        // No server owns the name yet.
        try std.testing.expectError(error.Failed, notify.show(io, .{ .summary = "a", .body = "b" }));
        return;
    }

    const id = try notify.show(io, .{ .summary = "Room <b>", .body = "<a href=x>&</a>", .sound = true });
    // The server stops reading markup after the first notification.
    try std.testing.expectEqual(id, try notify.show(io, .{ .summary = "Room", .body = "1 < 2", .replaces = id }));
    try notify.close(io, id);

    const started = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Failed, notify.show(io, .{ .summary = "hang", .body = "" }));
    const waited = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    try std.testing.expect(waited < 4 * Notify.timeout_ms);
}
