//! Drives the Linux notification adapter against the fake server of `notify_test.sh`.
const std = @import("std");
const Notify = @import("notify.zig");

/// Runs the main loop of GLib, as GTK does in the app, until something happens to a notification.
fn next(notify: Notify, io: std.Io) !Notify.Event {
    const lib = std.c.dlopen("libglib-2.0.so.0", .{ .LAZY = true }) orelse return error.NoGlib;
    const iterate: *const fn (context: ?*anyopaque, may_block: c_int) callconv(.c) c_int = @ptrCast(std.c.dlsym(lib, "g_main_context_iteration") orelse return error.NoGlib);
    for (0..1000) |_| {
        while (iterate(null, 0) != 0) {}
        if (notify.poll()) |event| return event;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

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
    // The server also sent another action, a notice without a number and the click on another program.
    const expected = [_]Notify.Event{ .{ .activated = 99 }, .{ .activated = id }, .{ .closed = id } };
    for (expected) |event| try std.testing.expectEqual(event, try next(notify, io));
    // The server stops reading markup and offering actions after the first notification.
    try std.testing.expectEqual(id, try notify.show(io, .{ .summary = "Room", .body = "1 < 2", .replaces = id, .picture = .{ .rgba = &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, .width = 2, .height = 1 } }));
    try notify.close(io, id);

    const started = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Failed, notify.show(io, .{ .summary = "hang", .body = "" }));
    const waited = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    try std.testing.expect(waited < 4 * Notify.timeout_ms);

    // The server ends after this one.
    _ = try notify.show(io, .{ .summary = "quit", .body = "" });
    try std.testing.expectEqual(Notify.Event.reset, try next(notify, io));
    // Afterwards nothing is reported, and the adapter starts again when it is used.
    for (0..2) |_| {
        notify.stop(io);
        try std.testing.expectEqual(null, notify.poll());
        try std.testing.expectError(error.Failed, notify.show(io, .{ .summary = "a", .body = "b" }));
    }
    notify.stop(io);
}
