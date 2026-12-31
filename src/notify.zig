//! Desktop notifications of the OS. `show` and `close` block, so run them off the UI thread. The text
//! passes to the notification server, which may keep it. Clicks come back through `poll`.
const std = @import("std");
const builtin = @import("builtin");
const Macos = @import("notify_macos.zig");
const Windows = @import("notify_windows.zig");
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
    /// Shown beside the text where the system takes pixels, which is only Linux.
    picture: ?Picture = null,
};

pub const Picture = struct {
    /// Four bytes per pixel without padding.
    rgba: []const u8,
    width: u32,
    height: u32,
};

pub const Error = error{ Unavailable, Failed, OutOfMemory };

/// An ID can belong to another program or to an earlier account, so only those that are still known
/// may lead anywhere.
pub const Event = union(enum) {
    /// The user clicked the notification.
    activated: u32,
    closed: u32,
    /// The server went away, and its IDs mean nothing anymore.
    reset,
};

/// Brings events from the threads of the system to the one that calls `poll`. Bounded: the oldest
/// ones give way.
pub const Events = struct {
    mutex: std.atomic.Mutex = .unlocked,
    items: [32]Event = undefined,
    first: usize = 0,
    len: usize = 0,
    listener: ?Listener = null,

    /// `call` runs on the thread that brings the event, so it only wakes the one that polls.
    pub const Listener = struct { ctx: *anyopaque, call: *const fn (*anyopaque) void };

    fn lock(self: *Events) void {
        // Held for a few instructions only, and these threads have no `std.Io`.
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn listen(self: *Events, listener: ?Listener) void {
        self.lock();
        defer self.mutex.unlock();
        self.listener = listener;
    }

    pub fn push(self: *Events, event: Event) void {
        self.lock();
        if (self.len == self.items.len) {
            self.first = (self.first + 1) % self.items.len;
            self.len -= 1;
        }
        self.items[(self.first + self.len) % self.items.len] = event;
        self.len += 1;
        const listener = self.listener;
        self.mutex.unlock();
        if (listener) |l| l.call(l.ctx);
    }

    pub fn pop(self: *Events) ?Event {
        self.lock();
        defer self.mutex.unlock();
        if (self.len == 0) return null;
        defer {
            self.first = (self.first + 1) % self.items.len;
            self.len -= 1;
        }
        return self.items[self.first];
    }
};

/// Of the adapter of this system.
pub var events: Events = .{};

pub const VTable = struct {
    /// Returns the ID of the notification.
    show: *const fn (ctx: ?*anyopaque, io: std.Io, note: Note) Error!u32,
    close: *const fn (ctx: ?*anyopaque, io: std.Io, id: u32) Error!void,
    poll: *const fn (ctx: ?*anyopaque) ?Event = pollSystem,
    /// Ends the events.
    stop: *const fn (ctx: ?*anyopaque, io: std.Io) void,
};

fn pollSystem(_: ?*anyopaque) ?Event {
    return events.pop();
}

ctx: ?*anyopaque = null,
vtable: *const VTable = &unavailable_vtable,

pub const unavailable: Notify = .{};

pub fn isAlwaysUnavailable(self: Notify) bool {
    return self.vtable == &unavailable_vtable;
}

/// `org.freedesktop.Notifications` on Linux with a session bus, UserNotifications in an app bundle on
/// macOS, and the notification area on Windows. Call it on the main thread, before its loop runs.
pub fn platform(has_session_bus: bool) Notify {
    switch (builtin.os.tag) {
        .linux => if (has_session_bus) return .{ .vtable = &Freedesktop.vtable },
        .macos => if (Macos.start()) return .{ .vtable = &Macos.vtable },
        .windows => if (Windows.start()) return .{ .vtable = &Windows.vtable },
        else => {},
    }
    return unavailable;
}

pub fn show(self: Notify, io: std.Io, note: Note) Error!u32 {
    return self.vtable.show(self.ctx, io, note);
}

pub fn close(self: Notify, io: std.Io, id: u32) Error!void {
    return self.vtable.close(self.ctx, io, id);
}

/// What happened since the last call. Never blocks.
pub fn poll(self: Notify) ?Event {
    return self.vtable.poll(self.ctx);
}

/// Call it on the thread of `platform`, when no other call runs.
pub fn stop(self: Notify, io: std.Io) void {
    self.vtable.stop(self.ctx, io);
}

fn stopNothing(_: ?*anyopaque, _: std.Io) void {}

const unavailable_vtable: VTable = .{
    .stop = stopNothing,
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
    /// A click on the notification itself, by the specification.
    const default_action = "default";

    const Variant = opaque {};
    const Signal = fn (conn: *anyopaque, sender: ?[*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, name: [*:0]const u8, parameters: *Variant, data: ?*anyopaque) callconv(.c) void;
    const Api = struct {
        g_bus_get_sync: *const fn (bus: c_int, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?*anyopaque,
        g_dbus_connection_set_exit_on_close: *const fn (conn: *anyopaque, exit: c_int) callconv(.c) void,
        g_dbus_connection_call_sync: *const fn (conn: *anyopaque, name: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, method: [*:0]const u8, parameters: ?*Variant, reply_type: ?*anyopaque, flags: c_int, timeout: c_int, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?*Variant,
        g_dbus_connection_signal_subscribe: *const fn (conn: *anyopaque, sender: [*:0]const u8, interface: [*:0]const u8, member: ?[*:0]const u8, path: [*:0]const u8, arg0: ?[*:0]const u8, flags: c_int, callback: *const Signal, data: ?*anyopaque, free: ?*anyopaque) callconv(.c) c_uint,
        g_dbus_connection_signal_unsubscribe: *const fn (conn: *anyopaque, id: c_uint) callconv(.c) void,
        g_object_ref: *const fn (obj: *anyopaque) callconv(.c) *anyopaque,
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
        g_variant_new_from_data: *const fn (kind: *anyopaque, data: [*]const u8, size: usize, trusted: c_int, notify: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) ?*Variant,
        g_variant_new_tuple: *const fn (children: [*]const ?*Variant, count: usize) callconv(.c) ?*Variant,
        g_variant_get_child_value: *const fn (value: *Variant, index: usize) callconv(.c) *Variant,
        g_variant_n_children: *const fn (value: *Variant) callconv(.c) usize,
        g_variant_get_type_string: *const fn (value: *Variant) callconv(.c) [*:0]const u8,
        g_variant_get_uint32: *const fn (value: *Variant) callconv(.c) u32,
        g_variant_get_string: *const fn (value: *Variant, len: ?*usize) callconv(.c) [*:0]const u8,
        g_variant_unref: *const fn (value: *Variant) callconv(.c) void,
    };

    var mutex: std.Io.Mutex = .init;
    var state: enum { unknown, ready, absent } = .unknown;
    var api: Api = undefined;
    /// The connection that brings the signals. Holds a reference.
    var listening: ?*anyopaque = null;
    var subscriptions: [2]c_uint = undefined;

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
        if (listening != found) {
            unlisten();
            // GLib calls back on the main loop, which sleeps until then.
            subscriptions = .{
                api.g_dbus_connection_signal_subscribe(found, bus_name, bus_name, null, object_path, null, 0, onSignal, null, null),
                api.g_dbus_connection_signal_subscribe(found, "org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged", "/org/freedesktop/DBus", bus_name, 0, onOwner, null, null),
            };
            listening = api.g_object_ref(found);
        }
        return found;
    }

    fn unlisten() void {
        const conn = listening orelse return;
        listening = null;
        for (subscriptions) |id| api.g_dbus_connection_signal_unsubscribe(conn, id);
        api.g_object_unref(conn);
    }

    /// Any program on the bus may send something that looks like it, so the types are checked.
    fn hasType(parameters: *Variant, signature: Text) bool {
        return std.mem.eql(u8, std.mem.span(api.g_variant_get_type_string(parameters)), signature);
    }

    fn hasString(parameters: *Variant, index: usize, expected: Text) bool {
        const child = api.g_variant_get_child_value(parameters, index);
        defer api.g_variant_unref(child);
        return std.mem.eql(u8, std.mem.span(api.g_variant_get_string(child, null)), expected);
    }

    fn onSignal(_: *anyopaque, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, name: [*:0]const u8, parameters: *Variant, _: ?*anyopaque) callconv(.c) void {
        const is_click = std.mem.orderZ(u8, name, "ActionInvoked") == .eq;
        if (!is_click and std.mem.orderZ(u8, name, "NotificationClosed") != .eq) return;
        if (!hasType(parameters, if (is_click) "(us)" else "(uu)")) return;
        if (is_click and !hasString(parameters, 1, default_action)) return;
        const child = api.g_variant_get_child_value(parameters, 0);
        defer api.g_variant_unref(child);
        const id = api.g_variant_get_uint32(child);
        events.push(if (is_click) .{ .activated = id } else .{ .closed = id });
    }

    /// The next server counts from the start, so an old ID could be the one of another program.
    fn onOwner(_: *anyopaque, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, parameters: *Variant, _: ?*anyopaque) callconv(.c) void {
        if (hasType(parameters, "(sss)") and !hasString(parameters, 1, "")) events.push(.reset);
    }

    /// Consumes `parameters`. Unref the reply.
    fn call(conn: *anyopaque, method: [*:0]const u8, parameters: ?*Variant) Error!*Variant {
        var err: ?*anyopaque = null;
        const reply = api.g_dbus_connection_call_sync(conn, bus_name, object_path, bus_name, method, parameters, null, 0, timeout_ms, null, &err);
        if (err) |e| api.g_error_free(e);
        return reply orelse error.Failed;
    }

    const Capabilities = struct { markup: bool = false, actions: bool = false };

    fn capabilities(conn: *anyopaque) Error!Capabilities {
        const reply = try call(conn, "GetCapabilities", null);
        defer api.g_variant_unref(reply);
        const list = api.g_variant_get_child_value(reply, 0);
        defer api.g_variant_unref(list);
        var found: Capabilities = .{};
        for (0..api.g_variant_n_children(list)) |index| {
            if (hasString(list, index, "body-markup")) found.markup = true;
            if (hasString(list, index, "actions")) found.actions = true;
        }
        return found;
    }

    fn hint(key: [*:0]const u8, value: ?*Variant) ?*Variant {
        return api.g_variant_new_dict_entry(api.g_variant_new_string(key), api.g_variant_new_variant(value));
    }

    /// The structure `(iiibiiay)` of the specification.
    fn imageHint(bytes_type: *anyopaque, picture: Picture) ?*Variant {
        const fields = [_]?*Variant{
            api.g_variant_new_int32(@intCast(picture.width)),
            api.g_variant_new_int32(@intCast(picture.height)),
            api.g_variant_new_int32(@intCast(picture.width * 4)),
            api.g_variant_new_boolean(1),
            api.g_variant_new_int32(8),
            api.g_variant_new_int32(4),
            // The call that reads it returns before the caller frees the pixels.
            api.g_variant_new_from_data(bytes_type, picture.rgba.ptr, picture.rgba.len, 1, null, null),
        };
        return hint("image-data", api.g_variant_new_tuple(&fields, fields.len));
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
        const can = try capabilities(conn);
        const body = if (can.markup) try escapeMarkup(gpa, note.body) else try gpa.dupeSentinel(u8, note.body, 0);
        defer freeText(body);

        const string_type = api.g_variant_type_new("s") orelse return error.Failed;
        defer api.g_variant_type_free(string_type);
        const entry_type = api.g_variant_type_new("{sv}") orelse return error.Failed;
        defer api.g_variant_type_free(entry_type);
        // Made only if they are used, as the array is what frees them.
        const actions: [2]?*Variant = if (can.actions) .{ api.g_variant_new_string(default_action), api.g_variant_new_string("Open") } else @splat(null);
        const bytes_type = api.g_variant_type_new("ay") orelse return error.Failed;
        defer api.g_variant_type_free(bytes_type);
        const hints = [_]?*Variant{
            hint("category", api.g_variant_new_string("im.received")),
            hint("desktop-entry", api.g_variant_new_string(@import("app_id.zig").id)),
            if (note.sound) hint("sound-name", api.g_variant_new_string("message-new-instant")) else hint("suppress-sound", api.g_variant_new_boolean(1)),
            if (note.picture) |picture| imageHint(bytes_type, picture) else null,
        };
        const arguments = [_]?*Variant{
            api.g_variant_new_string("Zatrix"),
            api.g_variant_new_uint32(note.replaces),
            api.g_variant_new_string(""),
            api.g_variant_new_string(summary),
            api.g_variant_new_string(body),
            api.g_variant_new_array(string_type, &actions, if (can.actions) actions.len else 0),
            api.g_variant_new_array(entry_type, &hints, if (note.picture == null) hints.len - 1 else hints.len),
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

    fn stopImpl(_: ?*anyopaque, io: std.Io) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        unlisten();
    }

    const vtable: VTable = .{ .show = showImpl, .close = closeImpl, .stop = stopImpl };
} else struct {
    const vtable: VTable = unavailable_vtable;
};

/// Records what would be shown, for tests. Never reaches the desktop.
pub const Fake = struct {
    pub const Shown = struct { summary: []u8, body: []u8, replaces: u32, sound: bool, id: u32, picture: ?[]u8 = null };

    mutex: std.Io.Mutex = .init,
    shown: std.ArrayList(Shown) = .empty,
    closed: std.ArrayList(u32) = .empty,
    fail: bool = false,
    events: Events = .{},

    /// The user clicks the notification.
    pub fn activate(self: *Fake, id: u32) void {
        self.events.push(.{ .activated = id });
    }

    /// The user dismisses the notification.
    pub fn dismiss(self: *Fake, id: u32) void {
        self.events.push(.{ .closed = id });
    }

    fn pollImpl(ctx: ?*anyopaque) ?Event {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.events.pop();
    }

    pub fn deinit(self: *Fake) void {
        for (self.shown.items) |item| {
            gpa.free(item.summary);
            gpa.free(item.body);
            if (item.picture) |rgba| gpa.free(rgba);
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
            .picture = if (note.picture) |picture| try gpa.dupe(u8, picture.rgba) else null,
        });
        return id;
    }

    fn closeImpl(ctx: ?*anyopaque, io: std.Io, id: u32) Error!void {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.closed.append(gpa, id);
    }

    const fake_vtable: VTable = .{ .show = showImpl, .close = closeImpl, .poll = pollImpl, .stop = stopNothing };
};

test "markup characters are escaped" {
    const escaped = try escapeMarkup(std.testing.allocator, "<a href=x>&amp;</a>");
    defer std.testing.allocator.free(escaped);
    try std.testing.expectEqualStrings("&lt;a href=x&gt;&amp;amp;&lt;/a&gt;", escaped);
}

test "without a session bus or an adapter, notifications are unavailable" {
    // On Windows it would be the real one.
    if (builtin.os.tag != .windows) try std.testing.expect(platform(false).isAlwaysUnavailable());
    try std.testing.expectEqual(null, unavailable.poll());
    try std.testing.expectError(error.Unavailable, unavailable.show(std.testing.io, .{ .summary = "a", .body = "b" }));
}

test "events keep their order, wake the listener, and the newest ones stay" {
    var woken: usize = 0;
    var queue: Events = .{};
    queue.listen(.{ .ctx = &woken, .call = struct {
        fn call(ctx: *anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
        }
    }.call });
    try std.testing.expectEqual(null, queue.pop());
    for (0..40) |id| queue.push(.{ .activated = @intCast(id) });
    try std.testing.expectEqual(40, woken);
    queue.listen(null);
    queue.push(.reset);
    try std.testing.expectEqual(40, woken);
    for (9..40) |id| try std.testing.expectEqual(Event{ .activated = @intCast(id) }, queue.pop().?);
    try std.testing.expectEqual(Event.reset, queue.pop().?);
    try std.testing.expectEqual(null, queue.pop());
}

test {
    _ = Macos;
    _ = Windows;
}
