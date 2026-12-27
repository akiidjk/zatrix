//! Desktop notifications of macOS, through UserNotifications, which is loaded at runtime.
//!
//! The framework ends a program that is not in an app bundle, so there it is not touched and there are
//! no notifications. The strings that it gets are immutable and are released without being zeroed.
const std = @import("std");
const builtin = @import("builtin");
const Notify = @import("notify.zig");
const Text = []const u8;

/// Notifications of an earlier run stay in Notification Center, so each run marks its own.
const Identifier = struct {
    const prefix = "zatrix-";
    const max_len = prefix.len + 16 + 1 + 10;

    fn format(buf: *[max_len]u8, run: u64, id: u32) Text {
        return std.fmt.bufPrint(buf, prefix ++ "{x:0>16}-{d}", .{ run, id }) catch unreachable; // The longest numbers fit.
    }

    /// Null unless this run made it.
    fn parse(text: Text, run: u64) ?u32 {
        const at = prefix.len + 16 + 1;
        if (text.len <= at or text.len > max_len) return null;
        const id = std.fmt.parseInt(u32, text[at..], 10) catch return null;
        var buf: [max_len]u8 = undefined;
        return if (std.mem.eql(u8, format(&buf, run, id), text)) id else null;
    }
};

/// A bare program can have an identifier too, from an `Info.plist` within it.
fn isAppBundle(identifier: Text, path: Text) bool {
    return identifier.len > 0 and std.mem.endsWith(u8, std.mem.trimEnd(u8, path, "/"), ".app");
}

const is_macos = builtin.os.tag == .macos;

pub fn start() bool {
    return if (is_macos) Center.start() else false;
}

pub const vtable: Notify.VTable = if (is_macos) .{ .show = Center.show, .close = Center.close, .stop = Center.stop } else undefined;

const Center = struct {
    const objc = @import("nanoui").objc;
    const Object = objc.Object;

    const allow_sound: usize = 1 << 1;
    const allow_alert: usize = 1 << 2;
    const present_sound: usize = 1 << 1;
    const present_list: usize = 1 << 3;
    const present_banner: usize = 1 << 4;

    var mutex: std.Io.Mutex = .init;
    /// Null without notifications.
    var center: ?Object = null;
    var delegate: ?Object = null;
    var run: u64 = 0;
    var last: u32 = 0;

    fn start() bool {
        if (center != null) return true;
        const pool: objc.Pool = .push();
        defer pool.pop();
        const bundle = objc.msg(?Object, objc.class("NSBundle"), "mainBundle", .{}) orelse return false;
        if (!isAppBundle(
            objc.fromNSString(objc.msg(?Object, bundle, "bundleIdentifier", .{})),
            objc.fromNSString(objc.msg(?Object, bundle, "bundlePath", .{})),
        )) return false;
        _ = std.c.dlopen("/System/Library/Frameworks/UserNotifications.framework/UserNotifications", .{ .LAZY = true }) orelse return false;
        inline for (.{ "UNMutableNotificationContent", "UNNotificationRequest", "UNNotificationSound" }) |name| {
            if (objc.classOpt(name) == null) return false;
        }
        const class = objc.classOpt("UNUserNotificationCenter") orelse return false;
        const found = objc.msg(?Object, class, "currentNotificationCenter", .{}) orelse return false;
        std.c.arc4random_buf(@ptrCast(&run), @sizeOf(u64));
        _ = objc.defineClass(.{
            .name = "ZatrixNotificationDelegate",
            .protocols = &.{"UNUserNotificationCenterDelegate"},
            .methods = &.{
                .{ .name = "userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:", .imp = @ptrCast(&received), .types = "v@:@@@?" },
                .{ .name = "userNotificationCenter:willPresentNotification:withCompletionHandler:", .imp = @ptrCast(&willPresent), .types = "v@:@@@?" },
            },
        });
        // The center does not keep it alive.
        delegate = objc.new("ZatrixNotificationDelegate");
        objc.msg(void, found, "setDelegate:", .{delegate});
        center = objc.retain(found);
        return true;
    }

    /// The part of a block that calling it takes.
    const Handler = extern struct { isa: *anyopaque, flags: i32, reserved: i32, invoke: *const anyopaque };

    fn received(_: Object, _: objc.SEL, _: Object, response: Object, handler: *const Handler) callconv(.c) void {
        {
            const pool: objc.Pool = .push();
            defer pool.pop();
            const action = objc.fromNSString(objc.msg(?Object, response, "actionIdentifier", .{}));
            if (std.mem.eql(u8, action, "com.apple.UNNotificationDefaultActionIdentifier")) {
                const request = objc.msg(Object, objc.msg(Object, response, "notification", .{}), "request", .{});
                const identifier = objc.fromNSString(objc.msg(?Object, request, "identifier", .{}));
                if (Identifier.parse(identifier, run)) |id| Notify.events.push(.{ .activated = id });
            }
        }
        const invoke: *const fn (*const Handler) callconv(.c) void = @ptrCast(@alignCast(handler.invoke));
        invoke(handler);
    }

    /// Without it, nothing shows while the app is in front, also of rooms that are not open.
    fn willPresent(_: Object, _: objc.SEL, _: Object, _: Object, handler: *const Handler) callconv(.c) void {
        const invoke: *const fn (*const Handler, usize) callconv(.c) void = @ptrCast(@alignCast(handler.invoke));
        invoke(handler, present_banner | present_list | present_sound);
    }

    /// Waits for one completion handler, which can come after the wait is over.
    const Answer = struct {
        is_good: bool = false,
        done: objc.dispatch_semaphore_t,
        owners: std.atomic.Value(u8) = .init(2),

        fn init() Notify.Error!*Answer {
            const self = try std.heap.c_allocator.create(Answer);
            self.* = .{ .done = objc.dispatch_semaphore_create(0) };
            return self;
        }

        fn release(self: *Answer) void {
            if (self.owners.fetchSub(1, .acq_rel) != 1) return;
            objc.dispatch_release(@ptrCast(self.done));
            std.heap.c_allocator.destroy(self);
        }

        fn finish(self: *Answer, is_good: bool) void {
            self.is_good = is_good;
            _ = objc.dispatch_semaphore_signal(self.done);
            self.release();
        }

        fn granted(self: *Answer, is_granted: objc.BOOL, _: ?Object) void {
            self.finish(is_granted);
        }

        fn added(self: *Answer, failure: ?Object) void {
            self.finish(failure == null);
        }

        fn wait(self: *Answer) Notify.Error!void {
            defer self.release();
            const until = objc.dispatchTime(objc.DISPATCH_TIME_NOW, Notify.timeout_ms * std.time.ns_per_ms);
            if (objc.dispatch_semaphore_wait(self.done, until) != 0 or !self.is_good) return error.Failed;
        }
    };

    /// Asks the user the first time, and later only tells what they chose. What comes while they have
    /// not answered is not shown.
    fn authorize(target: Object) Notify.Error!void {
        const answer: *Answer = try .init();
        const block: objc.Block(Answer, &.{ objc.BOOL, ?Object }) = .init(answer, Answer.granted);
        objc.msg(void, target, "requestAuthorizationWithOptions:completionHandler:", .{ allow_alert | allow_sound, &block });
        return answer.wait();
    }

    fn show(_: ?*anyopaque, io: std.Io, note: Notify.Note) Notify.Error!u32 {
        const target = center orelse return error.Unavailable;
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const pool: objc.Pool = .push();
        defer pool.pop();
        try authorize(target);

        const id = if (note.replaces != 0) note.replaces else blk: {
            last +%= 1;
            if (last == 0) last = 1;
            break :blk last;
        };
        const content = objc.new("UNMutableNotificationContent");
        defer objc.release(content);
        objc.msg(void, content, "setTitle:", .{objc.nsString(note.summary)});
        objc.msg(void, content, "setBody:", .{objc.nsString(note.body)});
        if (note.sound) objc.msg(void, content, "setSound:", .{objc.msg(?Object, objc.class("UNNotificationSound"), "defaultSound", .{})});
        var buf: [Identifier.max_len]u8 = undefined;
        // One with the same identifier takes the place of the old one.
        const request = objc.msg(?Object, objc.class("UNNotificationRequest"), "requestWithIdentifier:content:trigger:", .{
            objc.nsString(Identifier.format(&buf, run, id)), content, @as(?Object, null),
        }) orelse return error.Failed;
        const answer: *Answer = try .init();
        const block: objc.Block(Answer, &.{?Object}) = .init(answer, Answer.added);
        objc.msg(void, target, "addNotificationRequest:withCompletionHandler:", .{ request, &block });
        try answer.wait();
        return id;
    }

    fn close(_: ?*anyopaque, io: std.Io, id: u32) Notify.Error!void {
        const target = center orelse return error.Unavailable;
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const pool: objc.Pool = .push();
        defer pool.pop();
        var buf: [Identifier.max_len]u8 = undefined;
        const list = objc.msg(Object, objc.class("NSArray"), "arrayWithObject:", .{objc.nsString(Identifier.format(&buf, run, id))});
        objc.msg(void, target, "removePendingNotificationRequestsWithIdentifiers:", .{list});
        objc.msg(void, target, "removeDeliveredNotificationsWithIdentifiers:", .{list});
    }

    fn stop(_: ?*anyopaque, io: std.Io) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const target = center orelse return;
        objc.msg(void, target, "setDelegate:", .{@as(?Object, null)});
        objc.release(target);
        center = null;
        if (delegate) |object| objc.release(object);
        delegate = null;
    }
};

test "only identifiers of this run lead to a notification" {
    var buf: [Identifier.max_len]u8 = undefined;
    const run = 0xabc;
    for ([_]u32{ 1, 42, std.math.maxInt(u32) }) |id| {
        const text = Identifier.format(&buf, run, id);
        try std.testing.expectEqual(id, Identifier.parse(text, run).?);
        try std.testing.expectEqual(null, Identifier.parse(text, run + 1));
    }
    try std.testing.expectEqualStrings("zatrix-0000000000000abc-42", Identifier.format(&buf, run, 42));
    for ([_]Text{ "", "zatrix-", "42", "zatrix-0000000000000abc-", "zatrix-0000000000000abc-042", "zatrix-0000000000000abc-+42", "zatrix-0000000000000ABC-42", "zatrix-0000000000000abc-4_2", "zatrix-0000000000000abc-4294967296", "!room:matrix.test" }) |text| {
        try std.testing.expectEqual(null, Identifier.parse(text, run));
    }
}

test "only a program in an app bundle has notifications" {
    try std.testing.expect(isAppBundle("org.zatrix.Zatrix", "/Applications/Zatrix.app"));
    try std.testing.expect(isAppBundle("org.zatrix.Zatrix", "/Applications/Zatrix.app/"));
    try std.testing.expect(!isAppBundle("", "/Applications/Zatrix.app"));
    try std.testing.expect(!isAppBundle("org.zatrix.Zatrix", "/usr/local/bin"));
    // The tests are no bundle themselves.
    try std.testing.expect(!start());
}
