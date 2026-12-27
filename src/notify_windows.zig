//! Desktop notifications of Windows: each has an icon in the notification area for as long as it shows,
//! with the text as its balloon, which Windows 10 and later draw as a toast.
//!
//! The toasts of WinRT need an app ID that an installer registers, and keep their text in a database on
//! the disk. Here the number of the icon is the ID, so a click says exactly which one it was.
const std = @import("std");
const builtin = @import("builtin");
const Notify = @import("notify.zig");
const Text = []const u8;

/// Copies as much of `text` as fits, with an ellipsis for the rest, and fills up with zeros. At least
/// one zero stays.
fn fill(out: []u16, text: Text) void {
    const room = out.len - 1;
    var len: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        var point: u21 = std.unicode.replacement_character;
        const size = std.unicode.utf8ByteSequenceLength(text[at]) catch 0;
        if (size == 0 or at + size > text.len) at += 1 else if (std.unicode.utf8Decode(text[at..][0..size])) |decoded| {
            point = decoded;
            at += size;
        } else |_| at += 1;
        if (point != '\n' and (point < ' ' or point >= 0x7f and point < 0xa0)) point = ' ';
        const units: usize = if (point > 0xffff) 2 else 1;
        if (len + units > room) {
            if (len == room) {
                len -= 1;
                // Not half of a pair.
                if (std.unicode.utf16IsLowSurrogate(out[len])) len -= 1;
            }
            out[len] = 0x2026;
            len += 1;
            break;
        }
        if (units == 1) out[len] = @intCast(point) else {
            out[len] = @intCast(0xd800 + ((point - 0x10000) >> 10));
            out[len + 1] = @intCast(0xdc00 + ((point - 0x10000) & 0x3ff));
        }
        len += units;
    }
    @memset(out[len..], 0);
}

/// The icons that are there. More would crowd the notification area.
const Icons = struct {
    mutex: std.atomic.Mutex = .unlocked,
    ids: [8]u32 = @splat(0),
    last: u32 = 0,

    fn lock(self: *Icons) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    const Added = struct { id: u32, evicted: ?u32 };

    /// A new ID each time, also for a replacement: what Windows still says of the old one then hits
    /// nothing.
    fn add(self: *Icons) Added {
        self.lock();
        defer self.mutex.unlock();
        self.last +%= 1;
        if (self.last == 0) self.last = 1;
        const oldest = self.ids[0];
        std.mem.copyForwards(u32, self.ids[0 .. self.ids.len - 1], self.ids[1..]);
        self.ids[self.ids.len - 1] = self.last;
        return .{ .id = self.last, .evicted = if (oldest == 0) null else oldest };
    }

    /// False if it is gone already.
    fn remove(self: *Icons, id: u32) bool {
        self.lock();
        defer self.mutex.unlock();
        if (id == 0) return false;
        const index = std.mem.findScalar(u32, &self.ids, id) orelse return false;
        // Free places are in front.
        std.mem.copyBackwards(u32, self.ids[1 .. index + 1], self.ids[0..index]);
        self.ids[0] = 0;
        return true;
    }
};

const wm_user = 0x400;
/// What the notification area says of an icon.
const Message = enum(u32) {
    /// Also a click on the icon itself.
    left_button_up = 0x202,
    balloon_hide = wm_user + 3,
    /// The time is over, or the user closed it.
    balloon_timeout = wm_user + 4,
    balloon_click = wm_user + 5,
    _,

    fn event(self: Message, id: u32) ?Notify.Event {
        return switch (self) {
            .left_button_up, .balloon_click => .{ .activated = id },
            .balloon_hide, .balloon_timeout => .{ .closed = id },
            _ => null,
        };
    }
};

const is_windows = builtin.os.tag == .windows;

pub fn start() bool {
    return if (is_windows) Shell.start() else false;
}

pub const vtable: Notify.VTable = if (is_windows) .{ .show = Shell.show, .close = Shell.close, .stop = Shell.stop } else undefined;

const Shell = struct {
    const Handle = *opaque {};
    const Guid = extern struct { a: u32 = 0, b: u16 = 0, c: u16 = 0, d: [8]u8 = @splat(0) };
    /// `NOTIFYICONDATAW`.
    const Data = extern struct {
        size: u32 = @sizeOf(Data),
        window: ?Handle,
        id: u32,
        flags: u32 = 0,
        message: u32 = 0,
        icon: ?Handle = null,
        tip: [128]u16 = @splat(0),
        state: u32 = 0,
        state_mask: u32 = 0,
        info: [256]u16 = @splat(0),
        version: u32 = 0,
        info_title: [64]u16 = @splat(0),
        info_flags: u32 = 0,
        guid: Guid = .{},
        balloon_icon: ?Handle = null,
    };
    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Data) == 976);
    }
    const Procedure = fn (Handle, u32, usize, isize) callconv(.winapi) isize;
    /// `WNDCLASSEXW`.
    const Class = extern struct {
        size: u32 = @sizeOf(Class),
        style: u32 = 0,
        procedure: *const Procedure,
        class_extra: i32 = 0,
        window_extra: i32 = 0,
        instance: ?Handle,
        icon: ?Handle = null,
        cursor: ?Handle = null,
        background: ?Handle = null,
        menu: ?[*:0]const u16 = null,
        name: [*:0]const u16,
        small_icon: ?Handle = null,
    };

    extern "shell32" fn Shell_NotifyIconW(message: u32, data: *Data) callconv(.winapi) i32;
    extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?Handle;
    extern "user32" fn RegisterClassExW(class: *const Class) callconv(.winapi) u16;
    extern "user32" fn CreateWindowExW(extended: u32, class: [*:0]const u16, title: ?[*:0]const u16, style: u32, x: i32, y: i32, width: i32, height: i32, parent: ?*const anyopaque, menu: ?Handle, instance: ?Handle, param: ?*anyopaque) callconv(.winapi) ?Handle;
    extern "user32" fn DestroyWindow(window: Handle) callconv(.winapi) i32;
    extern "user32" fn DefWindowProcW(window: Handle, message: u32, w: usize, l: isize) callconv(.winapi) isize;
    extern "user32" fn PostMessageW(window: Handle, message: u32, w: usize, l: isize) callconv(.winapi) i32;
    extern "user32" fn SetTimer(window: Handle, id: usize, ms: u32, call: ?*const anyopaque) callconv(.winapi) usize;
    extern "user32" fn KillTimer(window: Handle, id: usize) callconv(.winapi) i32;
    extern "user32" fn LoadIconW(instance: ?Handle, name: usize) callconv(.winapi) ?Handle;

    const wm_timer = 0x113;
    const wm_icon = 0x8000 + 1; // WM_APP + 1
    const wm_shown = wm_icon + 1;
    const nim_add = 0;
    const nim_modify = 1;
    const nim_delete = 2;
    const nif_message = 0x1;
    const nif_icon = 0x2;
    const nif_tip = 0x4;
    const nif_info = 0x10;
    const niif_info = 0x1;
    const niif_no_sound = 0x10;
    const niif_respect_quiet_time = 0x80;
    /// When nobody says that a balloon is gone. Windows shows one for five minutes at most.
    const longest_ms = 6 * std.time.ms_per_min;

    var mutex: std.Io.Mutex = .init;
    var icons: Icons = .{};
    var window: ?Handle = null;
    var image: ?Handle = null;

    /// The loop of the calling thread brings the messages.
    fn start() bool {
        if (window != null) return true;
        const instance = GetModuleHandleW(null);
        const name = std.unicode.utf8ToUtf16LeStringLiteral("ZatrixNotifications");
        _ = RegisterClassExW(&.{ .procedure = receive, .instance = instance, .name = name });
        const message_only: *const anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));
        window = CreateWindowExW(0, name, name, 0, 0, 0, 0, 0, message_only, null, instance, null);
        // The first icon of the program, or the one that Windows gives every program.
        image = LoadIconW(instance, 1) orelse LoadIconW(null, 32512);
        return window != null;
    }

    fn receive(handle: Handle, message: u32, w: usize, l: isize) callconv(.winapi) isize {
        const id: u32 = @truncate(w);
        switch (message) {
            wm_icon => {
                const said: Message = @fromBackingInt(@as(u32, @truncate(@as(usize, @bitCast(l)))));
                // Whatever comes after the first one is about an icon that is gone.
                if (said.event(id)) |event| if (remove(id)) Notify.events.push(event);
            },
            // A timer belongs to the thread of its window.
            wm_shown => _ = SetTimer(handle, id, longest_ms, null),
            wm_timer => if (remove(id)) Notify.events.push(.{ .closed = id }),
            else => return DefWindowProcW(handle, message, w, l),
        }
        return 0;
    }

    fn remove(id: u32) bool {
        if (!icons.remove(id)) return false;
        delete(id);
        return true;
    }

    fn delete(id: u32) void {
        var data: Data = .{ .window = window, .id = id };
        _ = Shell_NotifyIconW(nim_delete, &data);
        // From another thread it does nothing, and the timer finds no icon.
        _ = KillTimer(window.?, id);
    }

    fn show(_: ?*anyopaque, io: std.Io, note: Notify.Note) Notify.Error!u32 {
        const handle = window orelse return error.Unavailable;
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        _ = remove(note.replaces);
        const added = icons.add();
        if (added.evicted) |old| {
            delete(old);
            Notify.events.push(.{ .closed = old });
        }
        errdefer _ = remove(added.id);

        var data: Data = .{ .window = handle, .id = added.id, .flags = nif_message | nif_icon | nif_tip, .message = wm_icon, .icon = image };
        defer std.crypto.secureZero(u8, std.mem.asBytes(&data));
        fill(&data.tip, "Zatrix");
        if (Shell_NotifyIconW(nim_add, &data) == 0) return error.Failed;
        data.flags = nif_info;
        data.info_flags = niif_info | niif_respect_quiet_time;
        if (!note.sound) data.info_flags |= niif_no_sound;
        fill(&data.info_title, note.summary);
        // Without a text there is no balloon.
        fill(&data.info, if (note.body.len == 0) " " else note.body);
        if (Shell_NotifyIconW(nim_modify, &data) == 0) return error.Failed;
        _ = PostMessageW(handle, wm_shown, added.id, 0);
        return added.id;
    }

    fn close(_: ?*anyopaque, io: std.Io, id: u32) Notify.Error!void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        _ = remove(id);
    }

    /// An icon whose window is gone would stay until the pointer moves over it.
    fn stop(_: ?*anyopaque, io: std.Io) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const handle = window orelse return;
        for (icons.ids) |id| _ = remove(id);
        _ = DestroyWindow(handle);
        window = null;
    }
};

fn expectFilled(comptime units: usize, expected: Text, text: Text) !void {
    var out: [units]u16 = @splat(0xaaaa);
    fill(&out, text);
    const len = std.mem.findScalar(u16, &out, 0).?;
    for (out[len..]) |unit| try std.testing.expectEqual(0, unit);
    const back = try std.unicode.utf16LeToUtf8Alloc(std.testing.allocator, out[0..len]);
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings(expected, back);
}

test "text is cut to the space that Windows has, never within a character" {
    try expectFilled(8, "", "");
    try expectFilled(8, "caffè 1", "caffè 1");
    try expectFilled(8, "caffè …", "caffè 12");
    try expectFilled(6, "ab🎉c", "ab🎉c");
    try expectFilled(6, "ab🎉…", "ab🎉cd");
    try expectFilled(6, "abc…", "abc🎉🎉");
    try expectFilled(6, "abcd…", "abcd🎉");
    try expectFilled(16, "a b\nc d", "a\tb\nc\x00d");
    try expectFilled(16, "a�b��", "a\xffb\xe2\x82");
    try expectFilled(64, @as([62]u8, @splat('x')) ++ "…", &@as([300]u8, @splat('x')));
    try expectFilled(256, @as([254]u8, @splat('x')) ++ "…", &@as([300]u8, @splat('x')));
}

test "each notification has its own icon, and the oldest gives way" {
    var icons: Icons = .{};
    for (1..9) |id| try std.testing.expectEqual(Icons.Added{ .id = @intCast(id), .evicted = null }, icons.add());
    try std.testing.expect(icons.remove(3));
    for ([_]u32{ 3, 0, 99 }) |id| try std.testing.expect(!icons.remove(id));
    try std.testing.expectEqual(Icons.Added{ .id = 9, .evicted = null }, icons.add());
    try std.testing.expectEqual(Icons.Added{ .id = 10, .evicted = 1 }, icons.add());
    try std.testing.expect(!icons.remove(1) and icons.remove(2) and icons.remove(10));
    // Zero means none.
    icons.last = std.math.maxInt(u32);
    try std.testing.expectEqual(1, icons.add().id);
}

test "a click opens the notification, and its end is told" {
    try std.testing.expectEqual(Notify.Event{ .activated = 7 }, @as(Message, @fromBackingInt(0x405)).event(7).?);
    try std.testing.expectEqual(Notify.Event{ .activated = 7 }, @as(Message, @fromBackingInt(0x202)).event(7).?);
    for ([_]u32{ 0x403, 0x404 }) |gone| try std.testing.expectEqual(Notify.Event{ .closed = 7 }, @as(Message, @fromBackingInt(gone)).event(7).?);
    // It appeared, or the pointer moved over the icon.
    for ([_]u32{ 0x402, 0x200 }) |other| try std.testing.expectEqual(null, @as(Message, @fromBackingInt(other)).event(7));
}
