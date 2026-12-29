//! Lets the desktop ask the user which screen or window to share: `org.freedesktop.portal.ScreenCast`, which
//! Wayland needs and X11 often has too. The pictures then come from PipeWire. GDBus is found at run time, as
//! in `src/notify.zig`, so no build needs it.
//!
//! The answer takes as long as the user does, so a thread of its own waits for it. It never calls back: the
//! owner looks at `state`. The thread stays for as long as the share, to hear when the desktop ends it.
const std = @import("std");
const builtin = @import("builtin");
const ScreenPortal = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

const is_supported = builtin.os.tag == .linux;
const bus_name = "org.freedesktop.portal.Desktop";
const object_path = "/org/freedesktop/portal/desktop";
const screen_cast = "org.freedesktop.portal.ScreenCast";
const session_bus: c_int = 2;
/// The first call can start the portal. The user has no limit.
const timeout_ms = 10_000;

pub const State = enum(u8) {
    asking,
    /// `node` and `fd` are set.
    ready,
    /// The user wants to share nothing.
    refused,
    /// This desktop has no such portal, so nobody was asked.
    unavailable,
    /// It was shared, and the desktop ended that.
    ended,
};
const Error = error{ Unavailable, Refused };

const Variant = opaque {};
const Signal = fn (conn: *anyopaque, sender: ?[*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, name: [*:0]const u8, parameters: *Variant, self: *ScreenPortal) callconv(.c) void;
const Api = struct {
    g_bus_get_sync: *const fn (bus: c_int, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?*anyopaque,
    g_dbus_connection_set_exit_on_close: *const fn (conn: *anyopaque, exit: c_int) callconv(.c) void,
    g_dbus_connection_get_unique_name: *const fn (conn: *anyopaque) callconv(.c) ?[*:0]const u8,
    g_dbus_connection_call: *const fn (conn: *anyopaque, name: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, method: [*:0]const u8, parameters: ?*Variant, reply_type: ?*anyopaque, flags: c_int, timeout: c_int, cancellable: ?*anyopaque, callback: ?*anyopaque, data: ?*anyopaque) callconv(.c) void,
    g_dbus_connection_flush_sync: *const fn (conn: *anyopaque, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) c_int,
    g_dbus_connection_call_with_unix_fd_list_sync: *const fn (conn: *anyopaque, name: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, method: [*:0]const u8, parameters: ?*Variant, reply_type: ?*anyopaque, flags: c_int, timeout: c_int, fds: ?*anyopaque, out_fds: *?*anyopaque, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?*Variant,
    g_dbus_connection_signal_subscribe: *const fn (conn: *anyopaque, sender: [*:0]const u8, interface: [*:0]const u8, member: ?[*:0]const u8, path: [*:0]const u8, arg0: ?[*:0]const u8, flags: c_int, callback: *const Signal, self: *ScreenPortal, free: ?*anyopaque) callconv(.c) c_uint,
    g_dbus_connection_signal_unsubscribe: *const fn (conn: *anyopaque, id: c_uint) callconv(.c) void,
    g_unix_fd_list_get: *const fn (list: *anyopaque, index: c_int, err: *?*anyopaque) callconv(.c) c_int,
    g_cancellable_new: *const fn () callconv(.c) *anyopaque,
    g_cancellable_cancel: *const fn (cancellable: *anyopaque) callconv(.c) void,
    g_cancellable_is_cancelled: *const fn (cancellable: *anyopaque) callconv(.c) c_int,
    g_main_context_new: *const fn () callconv(.c) *anyopaque,
    g_main_context_unref: *const fn (context: *anyopaque) callconv(.c) void,
    g_main_context_push_thread_default: *const fn (context: *anyopaque) callconv(.c) void,
    g_main_context_pop_thread_default: *const fn (context: *anyopaque) callconv(.c) void,
    g_main_context_iteration: *const fn (context: *anyopaque, may_block: c_int) callconv(.c) c_int,
    g_main_context_wakeup: *const fn (context: *anyopaque) callconv(.c) void,
    g_object_unref: *const fn (obj: *anyopaque) callconv(.c) void,
    g_error_free: *const fn (err: *anyopaque) callconv(.c) void,
    /// Ends the process for a wrong format, so each one here is fixed.
    g_variant_new_parsed: *const fn (format: [*:0]const u8, ...) callconv(.c) *Variant,
    /// A type is its own signature in memory.
    g_variant_lookup_value: *const fn (dictionary: *Variant, key: [*:0]const u8, kind: ?[*:0]const u8) callconv(.c) ?*Variant,
    g_variant_get_variant: *const fn (value: *Variant) callconv(.c) *Variant,
    g_variant_get_child_value: *const fn (value: *Variant, index: usize) callconv(.c) *Variant,
    g_variant_n_children: *const fn (value: *Variant) callconv(.c) usize,
    g_variant_get_type_string: *const fn (value: *Variant) callconv(.c) [*:0]const u8,
    g_variant_get_uint32: *const fn (value: *Variant) callconv(.c) u32,
    g_variant_get_handle: *const fn (value: *Variant) callconv(.c) i32,
    g_variant_get_string: *const fn (value: *Variant, len: ?*usize) callconv(.c) [*:0]const u8,
    g_variant_unref: *const fn (value: *Variant) callconv(.c) void,
};

/// Null without GLib. Never closed, as it cannot be unloaded.
var api: ?Api = null;

fn load() ?*const Api {
    if (!is_supported) return null;
    if (api == null) {
        var found: Api = undefined;
        var libs: [2]*anyopaque = undefined;
        for (&libs, [_][*:0]const u8{ "libgio-2.0.so.0", "libglib-2.0.so.0" }) |*lib, name| lib.* = std.c.dlopen(name, .{ .LAZY = true }) orelse return null;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            const symbol = for (libs) |lib| {
                if (std.c.dlsym(lib, name ++ "")) |symbol| break symbol;
            } else return null;
            @field(found, name) = @ptrCast(@alignCast(symbol));
        }
        api = found;
    }
    return &api.?;
}

glib: *const Api,
/// Tells this share from others of the same process.
token: u32,
cancellable: *anyopaque,
/// Brings the signals to the thread.
context: *anyopaque,
thread: std.Thread = undefined,
state: std.atomic.Value(State) = .init(.asking),
/// Of PipeWire, once `ready`. `stop` closes the file.
node: u32 = 0,
fd: c_int = -1,

// Of the thread.
answer: ?struct { code: u32, results: *Variant } = null,
is_closed: bool = false,

/// Asks the user. Null if there is nothing to ask with. End it with `stop`. Not from two threads at once.
pub fn start(io: std.Io) ?*ScreenPortal {
    if (!is_supported) return null;
    const glib = load() orelse return null;
    const self = gpa.create(ScreenPortal) catch return null;
    self.* = .{ .glib = glib, .token = undefined, .cancellable = glib.g_cancellable_new(), .context = glib.g_main_context_new() };
    io.random(@ptrCast(&self.token));
    self.thread = std.Thread.spawn(.{}, run, .{self}) catch {
        self.free();
        return null;
    };
    return self;
}

/// Takes the question or the share away from the desktop too. What reads `fd` has to end before.
pub fn stop(self: *ScreenPortal) void {
    self.glib.g_cancellable_cancel(self.cancellable);
    self.glib.g_main_context_wakeup(self.context);
    self.thread.join();
    if (self.fd >= 0) _ = std.c.close(self.fd);
    self.free();
}

fn free(self: *ScreenPortal) void {
    self.glib.g_object_unref(self.cancellable);
    self.glib.g_main_context_unref(self.context);
    gpa.destroy(self);
}

fn run(self: *ScreenPortal) void {
    self.glib.g_main_context_push_thread_default(self.context);
    defer self.glib.g_main_context_pop_thread_default(self.context);
    const last: State = if (self.share()) .ended else |err| switch (err) {
        error.Unavailable => .unavailable,
        error.Refused => .refused,
    };
    self.state.store(last, .release);
}

/// Returns once the share is over.
fn share(self: *ScreenPortal) Error!void {
    const glib = self.glib;
    var err: ?*anyopaque = null;
    const found = glib.g_bus_get_sync(session_bus, self.cancellable, &err);
    if (err) |e| glib.g_error_free(e);
    const conn = found orelse return error.Unavailable;
    defer glib.g_object_unref(conn);
    // A closing bus would otherwise end the call.
    glib.g_dbus_connection_set_exit_on_close(conn, 0);
    const cursors = self.property(conn, "AvailableCursorModes");
    const sources = self.property(conn, "AvailableSourceTypes") orelse return error.Unavailable;

    var buffers: [2][256]u8 = undefined;
    const session = self.pathOf(&buffers[0], conn, "session", "") orelse return error.Unavailable;
    // Also while it is only asked for, as it may come after nobody waits for it any more.
    defer self.end(conn, session, "org.freedesktop.portal.Session");
    const closed = glib.g_dbus_connection_signal_subscribe(conn, bus_name, "org.freedesktop.portal.Session", "Closed", session, null, 0, onClosed, self, null);
    defer glib.g_dbus_connection_signal_unsubscribe(conn, closed);

    var name: [32]u8 = undefined;
    const session_token = self.tokenOf(&name, "");
    {
        var step: [32]u8 = undefined;
        const token = self.tokenOf(&step, "a");
        const created = self.ask(conn, "a", "CreateSession", glib.g_variant_new_parsed("({'handle_token': <%s>, 'session_handle_token': <%s>},)", token.ptr, session_token.ptr)) catch return error.Unavailable;
        defer glib.g_variant_unref(created);
        // Every portal since 2017 uses the name that it was given.
        const handle = glib.g_variant_lookup_value(created, "session_handle", "s") orelse return error.Unavailable;
        defer glib.g_variant_unref(handle);
        if (std.mem.orderZ(u8, glib.g_variant_get_string(handle, null), session) != .eq) return error.Unavailable;
    }
    {
        const monitor_or_window = 3;
        const hidden: u32 = 1;
        const embedded: u32 = 2;
        const kinds = sources & monitor_or_window;
        var step: [32]u8 = undefined;
        const token = self.tokenOf(&step, "b");
        const chosen = try self.ask(conn, "b", "SelectSources", glib.g_variant_new_parsed("(%o, {'handle_token': <%s>, 'types': <%u>, 'multiple': <false>, 'cursor_mode': <%u>})", session.ptr, token.ptr, if (kinds == 0) 1 else kinds, if ((cursors orelse 0) & embedded != 0) embedded else hidden));
        glib.g_variant_unref(chosen);
    }
    {
        var step: [32]u8 = undefined;
        const token = self.tokenOf(&step, "c");
        const started = self.ask(conn, "c", "Start", glib.g_variant_new_parsed("(%o, '', {'handle_token': <%s>})", session.ptr, token.ptr)) catch return error.Refused;
        defer glib.g_variant_unref(started);
        self.node = nodeOf(glib, started) orelse return error.Refused;
    }
    self.fd = self.openRemote(conn, session) orelse return error.Refused;
    self.state.store(.ready, .release);
    while (!self.isOver()) _ = glib.g_main_context_iteration(self.context, 1);
}

fn isOver(self: *const ScreenPortal) bool {
    return self.is_closed or self.glib.g_cancellable_is_cancelled(self.cancellable) != 0;
}

fn tokenOf(self: *const ScreenPortal, buffer: *[32]u8, step: Text) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, "zatrix{d}{s}", .{ self.token, step }, 0) catch unreachable;
}

/// Where the portal puts what this connection asks for: `:1.42` becomes `1_42`.
fn pathOf(self: *const ScreenPortal, buffer: *[256]u8, conn: *anyopaque, kind: Text, step: Text) ?[:0]const u8 {
    var token: [32]u8 = undefined;
    return handlePath(buffer, std.mem.span(self.glib.g_dbus_connection_get_unique_name(conn) orelse return null), kind, self.tokenOf(&token, step));
}

fn handlePath(buffer: *[256]u8, unique_name: Text, kind: Text, token: Text) ?[:0]const u8 {
    var sender: [128]u8 = undefined;
    const name = std.mem.cutPrefix(u8, unique_name, ":") orelse return null;
    if (name.len > sender.len) return null;
    _ = std.mem.replace(u8, name, ".", "_", &sender);
    return std.fmt.bufPrintSentinel(buffer, object_path ++ "/{s}/{s}/{s}", .{ kind, sender[0..name.len], token }, 0) catch null;
}

/// Consumes `parameters`. Unref the reply. `fds` gets a list for the methods that have one.
fn call(self: *ScreenPortal, conn: *anyopaque, interface: [*:0]const u8, method: [*:0]const u8, parameters: *Variant, fds: *?*anyopaque) ?*Variant {
    var err: ?*anyopaque = null;
    const reply = self.glib.g_dbus_connection_call_with_unix_fd_list_sync(conn, bus_name, object_path, interface, method, parameters, null, 0, timeout_ms, null, fds, self.cancellable, &err);
    if (err) |e| self.glib.g_error_free(e);
    return reply;
}

fn property(self: *ScreenPortal, conn: *anyopaque, name: [*:0]const u8) ?u32 {
    const glib = self.glib;
    var fds: ?*anyopaque = null;
    defer if (fds) |list| glib.g_object_unref(list);
    const reply = self.call(conn, "org.freedesktop.DBus.Properties", "Get", glib.g_variant_new_parsed("(%s, %s)", @as([*:0]const u8, screen_cast), name), &fds) orelse return null;
    defer glib.g_variant_unref(reply);
    if (!hasType(glib, reply, "(v)")) return null;
    const boxed = glib.g_variant_get_child_value(reply, 0);
    defer glib.g_variant_unref(boxed);
    const value = glib.g_variant_get_variant(boxed);
    defer glib.g_variant_unref(value);
    return if (hasType(glib, value, "u")) glib.g_variant_get_uint32(value) else null;
}

/// Calls a method that answers with a signal, and waits for that. Unref the results.
fn ask(self: *ScreenPortal, conn: *anyopaque, step: Text, method: [*:0]const u8, parameters: *Variant) Error!*Variant {
    const glib = self.glib;
    const interface = "org.freedesktop.portal.Request";
    var buffer: [256]u8 = undefined;
    const path = self.pathOf(&buffer, conn, "request", step).?;
    // Before the call, as the answer can be faster than its reply.
    const heard = glib.g_dbus_connection_signal_subscribe(conn, bus_name, interface, "Response", path, null, 0, onResponse, self, null);
    defer glib.g_dbus_connection_signal_unsubscribe(conn, heard);
    var fds: ?*anyopaque = null;
    defer if (fds) |list| glib.g_object_unref(list);
    const reply = self.call(conn, screen_cast, method, parameters, &fds);
    if (reply) |handle| glib.g_variant_unref(handle);
    // The dialog has to go when nobody waits for it.
    if (reply == null and !self.isOver()) return error.Unavailable;
    while (self.answer == null) {
        if (self.isOver()) {
            self.end(conn, path, interface);
            return error.Refused;
        }
        _ = glib.g_main_context_iteration(self.context, 1);
    }
    const answer = self.answer.?;
    self.answer = null;
    if (answer.code == 0) return answer.results;
    glib.g_variant_unref(answer.results);
    return error.Refused;
}

/// Closes a question or a session without waiting for an answer.
fn end(self: *ScreenPortal, conn: *anyopaque, path: [:0]const u8, interface: [*:0]const u8) void {
    self.glib.g_dbus_connection_call(conn, bus_name, path, interface, "Close", null, null, 0, -1, null, null, null);
    var err: ?*anyopaque = null;
    _ = self.glib.g_dbus_connection_flush_sync(conn, null, &err);
    if (err) |e| self.glib.g_error_free(e);
}

fn openRemote(self: *ScreenPortal, conn: *anyopaque, session: [:0]const u8) ?c_int {
    const glib = self.glib;
    var fds: ?*anyopaque = null;
    defer if (fds) |list| glib.g_object_unref(list);
    const reply = self.call(conn, screen_cast, "OpenPipeWireRemote", glib.g_variant_new_parsed("(%o, @a{sv} {})", session.ptr), &fds) orelse return null;
    defer glib.g_variant_unref(reply);
    if (!hasType(glib, reply, "(h)")) return null;
    const index = glib.g_variant_get_child_value(reply, 0);
    defer glib.g_variant_unref(index);
    var err: ?*anyopaque = null;
    // A copy of its own.
    const fd = glib.g_unix_fd_list_get(fds orelse return null, glib.g_variant_get_handle(index), &err);
    if (err) |e| glib.g_error_free(e);
    return if (fd >= 0) fd else null;
}

fn hasType(glib: *const Api, value: *Variant, signature: Text) bool {
    return std.mem.eql(u8, std.mem.span(glib.g_variant_get_type_string(value)), signature);
}

/// The first of the streams in the results of `Start`.
fn nodeOf(glib: *const Api, results: *Variant) ?u32 {
    const streams = glib.g_variant_lookup_value(results, "streams", "a(ua{sv})") orelse return null;
    defer glib.g_variant_unref(streams);
    if (glib.g_variant_n_children(streams) == 0) return null;
    const first = glib.g_variant_get_child_value(streams, 0);
    defer glib.g_variant_unref(first);
    const node = glib.g_variant_get_child_value(first, 0);
    defer glib.g_variant_unref(node);
    return glib.g_variant_get_uint32(node);
}

fn onResponse(_: *anyopaque, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, parameters: *Variant, self: *ScreenPortal) callconv(.c) void {
    const glib = self.glib;
    if (self.answer != null or !hasType(glib, parameters, "(ua{sv})")) return;
    const code = glib.g_variant_get_child_value(parameters, 0);
    defer glib.g_variant_unref(code);
    self.answer = .{ .code = glib.g_variant_get_uint32(code), .results = glib.g_variant_get_child_value(parameters, 1) };
}

fn onClosed(_: *anyopaque, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: *Variant, self: *ScreenPortal) callconv(.c) void {
    self.is_closed = true;
}

/// Whether X11 itself can give the pictures of the whole screen. Under Wayland it would only see old programs.
pub fn canGrab() bool {
    if (!is_supported) return false;
    return !isSet("WAYLAND_DISPLAY") and isSet("DISPLAY");
}

fn isSet(name: [*:0]const u8) bool {
    return std.mem.span(std.c.getenv(name) orelse return false).len > 0;
}

test "the portal is asked under the name of the connection" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("/org/freedesktop/portal/desktop/request/1_42/zatrix7a", handlePath(&buffer, ":1.42", "request", "zatrix7a").?);
    try std.testing.expectEqual(null, handlePath(&buffer, "org.example", "request", "a"));
}

test "only a list of streams names what is shared" {
    const glib = load() orelse return error.SkipZigTest;
    for ([_]struct { [*:0]const u8, ?u32 }{
        .{ "{'streams': <[(uint32 42, {'size': <(1920, 1080)>}), (uint32 43, {})]>}", 42 },
        .{ "{'streams': <@a(ua{sv}) []>}", null },
        .{ "{'streams': <'42'>}", null },
        .{ "@a{sv} {}", null },
    }) |case| {
        const results = glib.g_variant_new_parsed(case[0]);
        defer glib.g_variant_unref(results);
        try std.testing.expectEqual(case[1], nodeOf(glib, results));
    }
}
