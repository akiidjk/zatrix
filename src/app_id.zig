//! The name of Zatrix for the desktop on Linux. The files in `desktop` carry it too.
const builtin = @import("builtin");
const std = @import("std");

pub const id = "org.zatrix.Zatrix";

/// NanoUI gives its windows no ID, and GTK falls back to the program name of GLib. Without this the
/// desktop cannot tell which desktop file a window belongs to. Has to run before GTK starts.
pub fn announce() void {
    if (builtin.os.tag != .linux) return;
    const lib = std.c.dlopen("libglib-2.0.so.0", .{ .LAZY = true }) orelse return;
    const set: *const fn ([*:0]const u8) callconv(.c) void = @ptrCast(@alignCast(std.c.dlsym(lib, "g_set_prgname") orelse return));
    set(id);
}

test "GLib knows the program by the ID of its desktop file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const lib = std.c.dlopen("libglib-2.0.so.0", .{ .LAZY = true }) orelse return error.SkipZigTest;
    const get: *const fn () callconv(.c) ?[*:0]const u8 = @ptrCast(@alignCast(std.c.dlsym(lib, "g_get_prgname").?));
    announce();
    try std.testing.expectEqualStrings(id, std.mem.span(get().?));
}
