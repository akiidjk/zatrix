//! Desktop notifications of the OS. Calls block, so run them off the UI thread. The text passes to
//! the notification server, which may keep it.
const std = @import("std");
const builtin = @import("builtin");
const Notify = @This();
const gpa = std.heap.c_allocator;
const Text = []const u8;

/// A server that does not answer within this is reported as a failure.
pub const timeout_ms = 2000;

pub const Note = struct {
    /// Plain UTF-8 without NUL.
    summary: Text,
    /// Plain UTF-8 without NUL. The adapter escapes it where the server reads markup.
    body: Text,
    /// Notification to replace, or zero for a new one.
    replaces: u32 = 0,
    /// Asks the server for its message sound. False asks for silence.
    sound: bool = false,
};

pub const Error = error{ Unavailable, Failed, OutOfMemory };

const VTable = struct {
    /// Returns the ID of the notification.
    show: *const fn (ctx: ?*anyopaque, io: std.Io, note: Note) Error!u32,
    close: *const fn (ctx: ?*anyopaque, io: std.Io, id: u32) Error!void,
};

ctx: ?*anyopaque = null,
vtable: *const VTable = &unavailable_vtable,

pub const unavailable: Notify = .{};

pub fn isAlwaysUnavailable(self: Notify) bool {
    return self.vtable == &unavailable_vtable;
}

/// `org.freedesktop.Notifications` on Linux with a session bus. Other targets have no adapter yet.
pub fn platform(has_session_bus: bool) Notify {
    if (builtin.os.tag == .linux and has_session_bus) return .{ .vtable = &Freedesktop.vtable };
    return unavailable;
}

pub fn show(self: Notify, io: std.Io, note: Note) Error!u32 {
    return self.vtable.show(self.ctx, io, note);
}

pub fn close(self: Notify, io: std.Io, id: u32) Error!void {
    return self.vtable.close(self.ctx, io, id);
}

const unavailable_vtable: VTable = .{
    .show = struct {
        fn call(_: ?*anyopaque, _: std.Io, _: Note) Error!u32 {
            return error.Unavailable;
        }
    }.call,
    .close = struct {
        fn call(_: ?*anyopaque, _: std.Io, _: u32) Error!void {
            return error.Unavailable;
        }
    }.call,
};

/// Escapes the characters that the body markup of the specification reads. The caller frees the
/// result after wiping it.
pub fn escapeMarkup(allocator: std.mem.Allocator, text: Text) error{OutOfMemory}![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // Never grows, so no unwiped copy is left behind.
    try out.ensureTotalCapacity(allocator, text.len * "&amp;".len + 1);
    for (text) |byte| switch (byte) {
        '&' => out.appendSliceAssumeCapacity("&amp;"),
        '<' => out.appendSliceAssumeCapacity("&lt;"),
        '>' => out.appendSliceAssumeCapacity("&gt;"),
        else => out.appendAssumeCapacity(byte),
    };
    return out.toOwnedSliceSentinel(allocator, 0);
}

/// GDBus of `libgio-2.0.so.0`, which GTK already loads.
const Freedesktop = if (builtin.os.tag == .linux) struct {
    const bus_name = "org.freedesktop.Notifications";
    const object_path = "/org/freedesktop/Notifications";
    const session_bus: c_int = 2;

    const Variant = opaque {};
    const Api = struct {
        g_bus_get_sync: *const fn (bus: c_int, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?*anyopaque,
        g_dbus_connection_set_exit_on_close: *const fn (conn: *anyopaque, exit: c_int) callconv(.c) void,
        g_dbus_connection_call_sync: *const fn (conn: *anyopaque, name: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, method: [*:0]const u8, parameters: ?*Variant, reply_type: ?*anyopaque, flags: c_int, timeout: c_int, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?*Variant,
        g_object_unref: *const fn (obj: *anyopaque) callconv(.c) void,
        g_error_free: *const fn (err: *anyopaque) callconv(.c) void,
        g_variant_type_new: *const fn (signature: [*:0]const u8) callconv(.c) ?*anyopaque,
        g_variant_type_free: *const fn (kind: *anyopaque) callconv(.c) void,
        g_variant_new_string: *const fn (value: [*:0]const u8) callconv(.c) ?*Variant,
        g_variant_new_uint32: *const fn (value: u32) callconv(.c) ?*Variant,
        g_variant_new_int32: *const fn (value: i32) callconv(.c) ?*Variant,
        g_variant_new_boolean: *const fn (value: c_int) callconv(.c) ?*Variant,
        g_variant_new_variant: *const fn (value: ?*Variant) callconv(.c) ?*Variant,
        g_variant_new_dict_entry: *const fn (key: ?*Variant, value: ?*Variant) callconv(.c) ?*Variant,
        g_variant_new_array: *const fn (child: ?*anyopaque, children: [*]const ?*Variant, count: usize) callconv(.c) ?*Variant,
        g_variant_new_tuple: *const fn (children: [*]const ?*Variant, count: usize) callconv(.c) ?*Variant,
        g_variant_get_child_value: *const fn (value: *Variant, index: usize) callconv(.c) *Variant,
        g_variant_n_children: *const fn (value: *Variant) callconv(.c) usize,
        g_variant_get_uint32: *const fn (value: *Variant) callconv(.c) u32,
        g_variant_get_string: *const fn (value: *Variant, len: ?*usize) callconv(.c) [*:0]const u8,
        g_variant_unref: *const fn (value: *Variant) callconv(.c) void,
    };

    var mutex: std.Io.Mutex = .init;
    var state: enum { unknown, ready, absent } = .unknown;
    var api: Api = undefined;

    fn ensureLoaded() bool {
        switch (state) {
            .ready => return true,
            .absent => return false,
            .unknown => {},
        }
        state = .absent;
        var libs: [2]*anyopaque = undefined;
        for (&libs, [_][*:0]const u8{ "libgio-2.0.so.0", "libglib-2.0.so.0" }) |*lib, name| {
            lib.* = std.c.dlopen(name, .{ .LAZY = true }) orelse return false;
        }
        inline for (@typeInfo(Api).@"struct".field_names) |field_name| {
            const symbol = for (libs) |lib| {
                if (std.c.dlsym(lib, field_name ++ "")) |found| break found;
            } else return false;
            @field(api, field_name) = @ptrCast(@alignCast(symbol));
        }
        state = .ready;
        return true;
    }

    fn connect() Error!*anyopaque {
        if (!ensureLoaded()) return error.Unavailable;
        var err: ?*anyopaque = null;
        const conn = api.g_bus_get_sync(session_bus, null, &err);
        if (err) |e| api.g_error_free(e);
        const found = conn orelse return error.Unavailable;
        // A closing bus would otherwise end the app.
        api.g_dbus_connection_set_exit_on_close(found, 0);
        return found;
    }

    /// Consumes `parameters`. Unref the reply.
    fn call(conn: *anyopaque, method: [*:0]const u8, parameters: ?*Variant) Error!*Variant {
        var err: ?*anyopaque = null;
        const reply = api.g_dbus_connection_call_sync(conn, bus_name, object_path, bus_name, method, parameters, null, 0, timeout_ms, null, &err);
        if (err) |e| api.g_error_free(e);
        return reply orelse error.Failed;
    }

    fn readsMarkup(conn: *anyopaque) Error!bool {
        const reply = try call(conn, "GetCapabilities", null);
        defer api.g_variant_unref(reply);
        const list = api.g_variant_get_child_value(reply, 0);
        defer api.g_variant_unref(list);
        for (0..api.g_variant_n_children(list)) |index| {
            const item = api.g_variant_get_child_value(list, index);
            defer api.g_variant_unref(item);
            if (std.mem.eql(u8, std.mem.span(api.g_variant_get_string(item, null)), "body-markup")) return true;
        }
        return false;
    }

    fn hint(key: [*:0]const u8, value: ?*Variant) ?*Variant {
        return api.g_variant_new_dict_entry(api.g_variant_new_string(key), api.g_variant_new_variant(value));
    }

    fn freeText(text: [:0]u8) void {
        std.crypto.secureZero(u8, text);
        gpa.free(text);
    }

    fn showImpl(_: ?*anyopaque, io: std.Io, note: Note) Error!u32 {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const conn = try connect();
        defer api.g_object_unref(conn);
        const summary = try gpa.dupeSentinel(u8, note.summary, 0);
        defer freeText(summary);
        const body = if (try readsMarkup(conn)) try escapeMarkup(gpa, note.body) else try gpa.dupeSentinel(u8, note.body, 0);
        defer freeText(body);

        const string_type = api.g_variant_type_new("s") orelse return error.Failed;
        defer api.g_variant_type_free(string_type);
        const entry_type = api.g_variant_type_new("{sv}") orelse return error.Failed;
        defer api.g_variant_type_free(entry_type);
        const no_actions = [_]?*Variant{null};
        const hints = [_]?*Variant{
            hint("category", api.g_variant_new_string("im.received")),
            if (note.sound) hint("sound-name", api.g_variant_new_string("message-new-instant")) else hint("suppress-sound", api.g_variant_new_boolean(1)),
        };
        const arguments = [_]?*Variant{
            api.g_variant_new_string("Zatrix"),
            api.g_variant_new_uint32(note.replaces),
            api.g_variant_new_string(""),
            api.g_variant_new_string(summary),
            api.g_variant_new_string(body),
            api.g_variant_new_array(string_type, &no_actions, 0),
            api.g_variant_new_array(entry_type, &hints, hints.len),
            // The default of the server.
            api.g_variant_new_int32(-1),
        };
        const reply = try call(conn, "Notify", api.g_variant_new_tuple(&arguments, arguments.len));
        defer api.g_variant_unref(reply);
        const id = api.g_variant_get_child_value(reply, 0);
        defer api.g_variant_unref(id);
        return api.g_variant_get_uint32(id);
    }

    fn closeImpl(_: ?*anyopaque, io: std.Io, id: u32) Error!void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const conn = try connect();
        defer api.g_object_unref(conn);
        const arguments = [_]?*Variant{api.g_variant_new_uint32(id)};
        const reply = try call(conn, "CloseNotification", api.g_variant_new_tuple(&arguments, arguments.len));
        api.g_variant_unref(reply);
    }

    const vtable: VTable = .{ .show = showImpl, .close = closeImpl };
} else struct {
    const vtable: VTable = unavailable_vtable;
};

/// Records what would be shown, for tests. Never reaches the desktop.
pub const Fake = struct {
    pub const Shown = struct { summary: []u8, body: []u8, replaces: u32, sound: bool, id: u32 };

    mutex: std.Io.Mutex = .init,
    shown: std.ArrayList(Shown) = .empty,
    closed: std.ArrayList(u32) = .empty,
    fail: bool = false,

    pub fn deinit(self: *Fake) void {
        for (self.shown.items) |item| {
            gpa.free(item.summary);
            gpa.free(item.body);
        }
        self.shown.deinit(gpa);
        self.closed.deinit(gpa);
    }

    pub fn notify(self: *Fake) Notify {
        return .{ .ctx = self, .vtable = &fake_vtable };
    }

    fn showImpl(ctx: ?*anyopaque, io: std.Io, note: Note) Error!u32 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.fail) return error.Failed;
        const id: u32 = if (note.replaces != 0) note.replaces else @intCast(self.shown.items.len + 1);
        try self.shown.append(gpa, .{
            .summary = try gpa.dupe(u8, note.summary),
            .body = try gpa.dupe(u8, note.body),
            .replaces = note.replaces,
            .sound = note.sound,
            .id = id,
        });
        return id;
    }

    fn closeImpl(ctx: ?*anyopaque, io: std.Io, id: u32) Error!void {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.closed.append(gpa, id);
    }

    const fake_vtable: VTable = .{ .show = showImpl, .close = closeImpl };
};

test "markup characters are escaped" {
    const escaped = try escapeMarkup(std.testing.allocator, "<a href=x>&amp;</a>");
    defer std.testing.allocator.free(escaped);
    try std.testing.expectEqualStrings("&lt;a href=x&gt;&amp;amp;&lt;/a&gt;", escaped);
}

test "without a session bus or an adapter, notifications are unavailable" {
    try std.testing.expect(platform(false).isAlwaysUnavailable());
    try std.testing.expectError(error.Unavailable, unavailable.show(std.testing.io, .{ .summary = "a", .body = "b" }));
}
