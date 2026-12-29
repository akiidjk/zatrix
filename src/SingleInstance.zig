//! One running Zatrix for each data folder. The first holds a lock on a file there, which the system
//! drops when the process ends, however it ends. A later start hands its link to the first one and
//! exits. The first answers on the UI thread, so an app that hangs or is about to quit does not.
//!
//! The way there is a Unix socket beside the lock, and on Windows a window that never shows, which only
//! programs on the same desktop reach.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const DeepLink = @import("client/DeepLink.zig");
const SingleInstance = @This();
const Io = std.Io;
const Text = []const u8;
const gpa = std.heap.c_allocator;
const is_windows = builtin.os.tag == .windows;

/// Long enough for the first one to open its window, or to finish after it was closed.
pub const default_patience: Io.Duration = .fromSeconds(10);
/// How long the UI waits for a start that connected but does not send.
const max_read_ms = 250;
/// As `DeepLink.Pending`: a longer link is cut, but stays too long to be followed.
const max_message = DeepLink.max_len + 1;
const answer = "k";

/// Gets the link, or nothing if there is none, on the UI thread.
pub const Listener = struct { ctx: *anyopaque, call: *const fn (*anyopaque, Text) void };

pub const Error = error{ NotAnswering, OutOfMemory } || Io.Dir.CreateDirPathError || Io.File.OpenError;

io: Io,
/// `<data_root>/zatrix`, allocated.
dir: []u8,
lock: Io.File,
listener: Listener = undefined,
channel: ?Channel = null,

/// Null if the first one took the link. An error if it did not, or if nobody can tell whether there is
/// one. Then the data folder must stay closed too.
pub fn begin(io: Io, data_root: Text, link: ?Text, patience: Io.Duration) Error!?SingleInstance {
    const dir = try std.fs.path.join(gpa, &.{ data_root, "zatrix" });
    errdefer gpa.free(dir);
    const permissions: Io.Dir.Permissions = if (@hasDecl(Io.Dir.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir, permissions);
    // It stays there: removing it would let two starts lock two files of the same name.
    const path = try std.fs.path.join(gpa, &.{ dir, "instance.lock" });
    defer gpa.free(path);
    // Private too, or another user could hold the lock where the folder is open to them.
    const only_owner: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;
    const deadline = Io.Clock.awake.now(io).addDuration(patience);
    while (true) {
        // First each time, as the one that had it can be gone.
        if (Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = only_owner })) |lock|
            return .{ .io = io, .dir = dir, .lock = lock }
        else |err| if (err != error.WouldBlock) return err;
        const message = if (link) |text| text[0..@min(text.len, max_message)] else "";
        if (Channel.send(io, dir, message, millisUntil(io, deadline))) {
            gpa.free(dir);
            return null;
        }
        if (millisUntil(io, deadline) == 0) return error.NotAnswering;
        Io.sleep(io, .fromMilliseconds(50), .awake) catch return error.NotAnswering;
    }
}

/// Answers later starts from here on. Call it on the UI thread once the app can follow links. It must not
/// move until `silence`.
pub fn listen(self: *SingleInstance, listener: Listener) !void {
    self.listener = listener;
    self.channel = @as(Channel, undefined);
    errdefer self.channel = null;
    try self.channel.?.open(self);
}

/// Later starts wait from here on, until `end` lets one of them begin.
pub fn silence(self: *SingleInstance) void {
    if (self.channel) |*channel| channel.close(self);
    self.channel = null;
}

/// Only once nothing uses the data folder any more.
pub fn end(self: *SingleInstance) void {
    self.silence();
    self.lock.close(self.io);
    gpa.free(self.dir);
    self.* = undefined;
}

/// False for what is neither a link nor empty. It is not followed, and not logged.
fn accept(self: *SingleInstance, message: Text) bool {
    if (message.len > max_message or message.len > 0 and !DeepLink.isLink(message)) return false;
    self.listener.call(self.listener.ctx, message);
    return true;
}

fn millisUntil(io: Io, deadline: Io.Timestamp) u31 {
    const left = Io.Clock.awake.now(io).durationTo(deadline).toMilliseconds();
    return @intCast(std.math.clamp(left, 0, std.math.maxInt(u31)));
}

const Channel = if (is_windows) Window else Socket;

const Socket = struct {
    const net = Io.net;
    const posix = std.posix;

    server: net.Server,
    watch: ?nanoui.fdwatch.Watch,

    /// Where the socket is, as an address that is short enough. Linux gets it through the open folder, so
    /// that any folder will do. macOS has no such way, and there the whole path must fit.
    const Address = struct {
        folder: Io.Dir,
        buffer: [@typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len - 1]u8 = undefined,
        len: usize = 0,

        const name = "instance.sock";

        fn init(io: Io, dir: Text) !Address {
            var self: Address = .{ .folder = try Io.Dir.cwd().openDir(io, dir, .{}) };
            errdefer self.folder.close(io);
            const path = if (builtin.os.tag == .linux)
                std.fmt.bufPrint(&self.buffer, "/proc/self/fd/{d}/" ++ name, .{self.folder.handle})
            else
                std.fmt.bufPrint(&self.buffer, "{s}/" ++ name, .{dir});
            self.len = (path catch return error.NameTooLong).len;
            return self;
        }

        fn unix(self: *const Address) net.UnixAddress {
            return .{ .path = self.buffer[0..self.len] };
        }
    };

    fn open(self: *Socket, instance: *SingleInstance) !void {
        try self.bind(instance);
        errdefer self.close(instance);
        self.watch = try nanoui.fdwatch.readable(self.server.socket.handle, instance, readable);
    }

    fn bind(self: *Socket, instance: *SingleInstance) !void {
        const to: Address = try .init(instance.io, instance.dir);
        defer to.folder.close(instance.io);
        // Whoever has the lock may remove what a crash left.
        to.folder.deleteFile(instance.io, Address.name) catch |err| if (err != error.FileNotFound) return err;
        // Connecting takes the right to write. Another thread that makes a file meanwhile keeps it private too.
        const old = std.c.umask(0o077);
        defer _ = std.c.umask(old);
        self.* = .{ .server = try to.unix().listen(instance.io, .{}), .watch = null };
    }

    fn close(self: *Socket, instance: *SingleInstance) void {
        if (self.watch) |watch| watch.cancel();
        self.server.deinit(instance.io);
        const at: Address = Address.init(instance.io, instance.dir) catch return;
        defer at.folder.close(instance.io);
        at.folder.deleteFile(instance.io, Address.name) catch {};
    }

    fn readable(ctx: ?*anyopaque) callconv(.c) void {
        const instance: *SingleInstance = @ptrCast(@alignCast(ctx.?));
        instance.channel.?.serve(instance);
    }

    fn serve(self: *Socket, instance: *SingleInstance) void {
        const io = instance.io;
        if (!isReady(self.server.socket.handle, 0)) return;
        const stream = self.server.accept(io) catch return;
        defer stream.close(io);
        var buffer: [max_message + 1]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        const message = receive(io, stream, &buffer, max_read_ms) orelse return;
        if (instance.accept(message)) write(io, stream, answer) catch {};
    }

    fn send(io: Io, dir: Text, message: Text, wait_ms: u31) bool {
        const to: Address = Address.init(io, dir) catch return false;
        defer to.folder.close(io);
        const stream = to.unix().connect(io) catch return false;
        defer stream.close(io);
        write(io, stream, message) catch return false;
        stream.shutdown(io, .send) catch return false;
        var buffer: [answer.len + 1]u8 = undefined;
        return std.mem.eql(u8, receive(io, stream, &buffer, wait_ms) orelse return false, answer);
    }

    fn write(io: Io, stream: net.Stream, bytes: Text) !void {
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(bytes);
    }

    /// All until the other side ends. Null if that takes too long, or does not fit.
    fn receive(io: Io, stream: net.Stream, buffer: []u8, wait_ms: u31) ?Text {
        const deadline = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(wait_ms));
        // `Stream.read` does not compile with Zig 0.17.0.
        var reader = stream.reader(io, &.{});
        var len: usize = 0;
        while (len < buffer.len) {
            if (!isReady(stream.socket.handle, millisUntil(io, deadline))) return null;
            var parts: [1][]u8 = .{buffer[len..]};
            len += reader.interface.readVec(&parts) catch |err| return if (err == error.EndOfStream) buffer[0..len] else null;
        }
        return null;
    }

    fn isReady(fd: posix.fd_t, wait_ms: u31) bool {
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        return (posix.poll(&fds, wait_ms) catch return false) > 0;
    }
};

const Window = struct {
    const w = std.os.windows;
    const Hwnd = *opaque {};
    const Proc = *const fn (Hwnd, u32, usize, isize) callconv(.winapi) isize;
    const Class = extern struct {
        size: u32 = @sizeOf(Class),
        style: u32 = 0,
        proc: Proc,
        class_extra: i32 = 0,
        window_extra: i32 = 0,
        instance: ?*anyopaque,
        icon: ?*anyopaque = null,
        cursor: ?*anyopaque = null,
        background: ?*anyopaque = null,
        menu: ?[*:0]const u16 = null,
        name: [*:0]const u16,
        small_icon: ?*anyopaque = null,
    };
    const CopyData = extern struct { kind: usize = magic, len: u32, bytes: ?[*]const u8 };
    extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "user32" fn RegisterClassExW(*const Class) callconv(.winapi) u16;
    extern "user32" fn UnregisterClassW([*:0]const u16, ?*anyopaque) callconv(.winapi) i32;
    extern "user32" fn CreateWindowExW(u32, [*:0]const u16, [*:0]const u16, u32, i32, i32, i32, i32, ?Hwnd, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) ?Hwnd;
    extern "user32" fn DestroyWindow(Hwnd) callconv(.winapi) i32;
    extern "user32" fn DefWindowProcW(Hwnd, u32, usize, isize) callconv(.winapi) isize;
    extern "user32" fn SetWindowLongPtrW(Hwnd, i32, isize) callconv(.winapi) isize;
    extern "user32" fn GetWindowLongPtrW(Hwnd, i32) callconv(.winapi) isize;
    extern "user32" fn FindWindowExW(?Hwnd, ?Hwnd, [*:0]const u16, [*:0]const u16) callconv(.winapi) ?Hwnd;
    extern "user32" fn GetWindowThreadProcessId(Hwnd, *u32) callconv(.winapi) u32;
    extern "user32" fn AllowSetForegroundWindow(u32) callconv(.winapi) i32;
    extern "user32" fn SendMessageTimeoutW(Hwnd, u32, usize, *const CopyData, u32, u32, *usize) callconv(.winapi) isize;
    extern "user32" fn PeekMessageW(*[64]u8, ?Hwnd, u32, u32, u32) callconv(.winapi) i32;

    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZatrixInstance");
    /// HWND_MESSAGE, the parent of windows that only take messages.
    const only_messages: Hwnd = @ptrFromInt(std.math.maxInt(usize) - 2);
    const user_data = -21;
    const wm_copydata = 0x4a;
    const magic = 0x5a415452;
    const abort_if_hung = 0x2;

    hwnd: Hwnd,

    /// The name of the window tells the data folders apart.
    fn title(dir: Text) [16:0]u16 {
        var name: [16:0]u16 = undefined;
        for (std.fmt.bytesToHex(std.mem.toBytes(std.hash.Wyhash.hash(0, dir)), .lower), &name) |digit, *unit| unit.* = digit;
        name[16] = 0;
        return name;
    }

    fn open(self: *Window, instance: *SingleInstance) !void {
        const module = GetModuleHandleW(null);
        // It can be there already, from another listener of this process.
        _ = RegisterClassExW(&.{ .proc = received, .instance = module, .name = class_name });
        self.hwnd = CreateWindowExW(0, class_name, &title(instance.dir), 0, 0, 0, 0, 0, only_messages, null, module, null) orelse return error.NoWindow;
        _ = SetWindowLongPtrW(self.hwnd, user_data, @intCast(@intFromPtr(instance)));
    }

    fn close(self: *Window, _: *SingleInstance) void {
        _ = DestroyWindow(self.hwnd);
    }

    fn received(hwnd: Hwnd, message: u32, from: usize, data: isize) callconv(.winapi) isize {
        if (message != wm_copydata) return DefWindowProcW(hwnd, message, from, data);
        const user: usize = @bitCast(GetWindowLongPtrW(hwnd, user_data));
        if (user == 0 or data == 0) return 0;
        const instance: *SingleInstance = @ptrFromInt(user);
        const copy: *const CopyData = @ptrFromInt(@as(usize, @bitCast(data)));
        if (copy.kind != magic) return 0;
        const bytes: Text = if (copy.bytes) |bytes| bytes[0..copy.len] else "";
        return @intFromBool(instance.accept(bytes));
    }

    fn send(_: Io, dir: Text, message: Text, wait_ms: u31) bool {
        const hwnd = FindWindowExW(only_messages, null, class_name, &title(dir)) orelse return false;
        // Windows lets only the program that the user just started bring a window to the front.
        var process: u32 = 0;
        if (GetWindowThreadProcessId(hwnd, &process) != 0) _ = AllowSetForegroundWindow(process);
        var taken: usize = 0;
        const data: CopyData = .{ .len = @intCast(message.len), .bytes = if (message.len > 0) message.ptr else null };
        return SendMessageTimeoutW(hwnd, wm_copydata, 0, &data, abort_if_hung, @max(wait_ms, 1), &taken) != 0 and taken == 1;
    }

    /// What the message loop of the app does by itself.
    fn serve(_: *Window, _: *SingleInstance) void {
        var message: [64]u8 align(8) = undefined;
        _ = PeekMessageW(&message, null, 0, 0, 0);
    }
};

const testing = std.testing;

const Inbox = struct {
    count: usize = 0,
    link: DeepLink.Pending = .{},

    fn take(ctx: *anyopaque, link: Text) void {
        const self: *Inbox = @ptrCast(@alignCast(ctx));
        self.count += 1;
        self.link.hold(link);
    }

    fn listener(self: *Inbox) Listener {
        return .{ .ctx = self, .call = take };
    }
};

/// Listens without the main loop of an app, which would need a display. `serve` stands in for it.
fn listenHere(first: *SingleInstance, inbox: *Inbox) !void {
    first.listener = inbox.listener();
    first.channel = @as(Channel, undefined);
    errdefer first.channel = null;
    if (is_windows) try first.channel.?.open(first) else try first.channel.?.bind(first);
}

const Second = struct {
    root: Text,
    link: ?Text,
    patience: Io.Duration = .fromSeconds(20),
    result: Error!bool = undefined,
    is_done: std.atomic.Value(bool) = .init(false),

    /// Whether it became the first one.
    fn run(self: *Second) void {
        defer self.is_done.store(true, .release);
        var begun = begin(testing.io, self.root, self.link, self.patience) catch |err| {
            self.result = err;
            return;
        };
        if (begun) |*instance| instance.end();
        self.result = begun != null;
    }

    /// Runs it beside `first`, which answers meanwhile.
    fn start(self: *Second, first: *SingleInstance) !bool {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        defer thread.join();
        while (!self.is_done.load(.acquire)) {
            first.channel.?.serve(first);
            try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        return self.result;
    }
};

const Folder = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    fn init() !Folder {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        // A relative path is short enough for a socket anywhere.
        return .{ .tmp = tmp, .root = try std.fmt.allocPrintSentinel(gpa, ".zig-cache/tmp/{s}", .{&tmp.sub_path}, 0) };
    }

    fn deinit(self: *Folder) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }
};

test "a second start hands over its link, and begins once the first has ended" {
    var folder: Folder = try .init();
    defer folder.deinit();
    var inbox: Inbox = .{};
    var first = (try begin(testing.io, folder.root, null, .zero)).?;
    {
        defer first.end();
        try listenHere(&first, &inbox);
        for ([_]?Text{ "matrix:r/lobby:a.example", "https://matrix.to/#/@dave:a.example", null }, 1..) |link, count| {
            var second: Second = .{ .root = folder.root, .link = link };
            try testing.expect(!try second.start(&first));
            try testing.expectEqual(count, inbox.count);
            if (link) |text| try testing.expectEqualStrings(text, inbox.link.get().?) else try testing.expectEqual(null, inbox.link.get());
        }
        // Only the user can reach it, whatever the folder allows.
        if (!is_windows) for ([_]Text{ "zatrix", "zatrix/instance.lock", "zatrix/instance.sock" }) |file| {
            const stat = try folder.tmp.dir.statFile(testing.io, file, .{});
            try testing.expectEqual(0, stat.permissions.toMode() & 0o077);
        };
    }
    var next = (try begin(testing.io, folder.root, null, .zero)).?;
    next.end();
}

test "a first one that does not answer keeps the data closed, and the wait ends" {
    var folder: Folder = try .init();
    defer folder.deinit();
    var first = (try begin(testing.io, folder.root, null, .zero)).?;
    defer first.end();
    // It has no channel yet.
    try testing.expectError(error.NotAnswering, begin(testing.io, folder.root, "matrix:r/lobby:a.example", .fromMilliseconds(120)));
    // It has one, but its UI hangs.
    var inbox: Inbox = .{};
    try listenHere(&first, &inbox);
    var second: Second = .{ .root = folder.root, .link = "matrix:r/lobby:a.example", .patience = .fromMilliseconds(200) };
    const thread = try std.Thread.spawn(.{}, Second.run, .{&second});
    thread.join();
    try testing.expectError(error.NotAnswering, second.result);
    try testing.expectEqual(0, inbox.count);
}

test "of many starts at the same time, one is the first" {
    var folder: Folder = try .init();
    defer folder.deinit();
    const Racer = struct {
        fn run(root: Text, go: *std.atomic.Value(bool), result: *?SingleInstance, failure: *?Error) void {
            while (!go.load(.acquire)) std.atomic.spinLoopHint();
            result.* = begin(testing.io, root, null, .zero) catch |err| {
                failure.* = err;
                return;
            };
        }
    };
    for (0..20) |_| {
        var go: std.atomic.Value(bool) = .init(false);
        var threads: [4]std.Thread = undefined;
        var results: [4]?SingleInstance = @splat(null);
        var failures: [4]?Error = @splat(null);
        for (&threads, &results, &failures) |*thread, *result, *failure| thread.* = try std.Thread.spawn(.{}, Racer.run, .{ folder.root, &go, result, failure });
        go.store(true, .release);
        for (threads) |thread| thread.join();
        var count: usize = 0;
        for (&results, failures) |*result, failure| {
            if (result.*) |*instance| {
                count += 1;
                instance.end();
            } else try testing.expectEqual(error.NotAnswering, failure.?);
        }
        try testing.expectEqual(1, count);
    }
}

test "what a crash leaves does not stop the next start" {
    if (is_windows) return error.SkipZigTest; // There is no fork, and no file but the lock.
    var folder: Folder = try .init();
    defer folder.deinit();
    const child = std.c.fork();
    if (child == 0) {
        var crashed = (begin(testing.io, folder.root, null, .zero) catch std.c._exit(1)) orelse std.c._exit(1);
        var unused: Inbox = .{};
        listenHere(&crashed, &unused) catch std.c._exit(1);
        _ = std.c.kill(std.c.getpid(), .KILL);
        std.c._exit(1);
    }
    try testing.expect(child > 0);
    var status: c_int = 0;
    try testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    try testing.expectEqual(@as(c_int, @intCast(@backingInt(std.posix.SIG.KILL))), status & 0x7f);
    for ([_]Text{ "zatrix/instance.lock", "zatrix/instance.sock" }) |file| _ = try folder.tmp.dir.statFile(testing.io, file, .{});

    var first = (try begin(testing.io, folder.root, null, .zero)).?;
    defer first.end();
    var inbox: Inbox = .{};
    try listenHere(&first, &inbox);
    var second: Second = .{ .root = folder.root, .link = null };
    try testing.expect(!try second.start(&first));
    try testing.expectEqual(1, inbox.count);
}

test "two data folders do not know of each other" {
    var folders: [2]Folder = undefined;
    for (&folders) |*folder| folder.* = try .init();
    defer for (&folders) |*folder| folder.deinit();
    var inboxes: [2]Inbox = @splat(.{});
    var instances: [2]SingleInstance = undefined;
    for (&instances, &folders) |*instance, folder| instance.* = (try begin(testing.io, folder.root, null, .zero)).?;
    defer for (&instances) |*instance| instance.end();
    for (&instances, &inboxes) |*instance, *inbox| try listenHere(instance, inbox);
    var third: Second = .{ .root = folders[1].root, .link = "matrix:r/lobby:a.example" };
    try testing.expect(!try third.start(&instances[1]));
    try testing.expectEqual(0, inboxes[0].count);
    try testing.expectEqual(1, inboxes[1].count);
}

test "only links of a bounded size get through" {
    var folder: Folder = try .init();
    defer folder.deinit();
    var first = (try begin(testing.io, folder.root, null, .zero)).?;
    defer first.end();
    var inbox: Inbox = .{};
    try listenHere(&first, &inbox);

    const Raw = struct {
        fn run(io: Io, dir: Text, message: Text, result: *bool, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            result.* = Channel.send(io, dir, message, 5000);
        }
    };
    const huge: Text = "matrix:r/" ++ @as([100_000]u8, @splat('a'));
    for ([_]Text{ "javascript:alert(1)", "http://matrix.to/#/!a:b.example", "\x00", " matrix:r/a:b.example", huge, huge[0 .. max_message + 1] }) |message| {
        var result = true;
        var done: std.atomic.Value(bool) = .init(false);
        const thread = try std.Thread.spawn(.{}, Raw.run, .{ testing.io, first.dir, message, &result, &done });
        while (!done.load(.acquire)) {
            first.channel.?.serve(&first);
            try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        thread.join();
        try testing.expect(!result);
    }
    try testing.expectEqual(0, inbox.count);

    // From the command line it is cut, and still refused where links are followed.
    var second: Second = .{ .root = folder.root, .link = huge };
    try testing.expect(!try second.start(&first));
    try testing.expectError(error.InvalidLink, DeepLink.parse(testing.allocator, inbox.link.get().?));

    // One that connects and says nothing holds up the UI for a moment only.
    if (is_windows) return;
    const to: Socket.Address = try .init(testing.io, first.dir);
    defer to.folder.close(testing.io);
    const silent = try to.unix().connect(testing.io);
    defer silent.close(testing.io);
    const begun = Io.Clock.awake.now(testing.io);
    first.channel.?.serve(&first);
    try testing.expect(begun.untilNow(testing.io, .awake).toMilliseconds() < 5000);
    try testing.expectEqual(1, inbox.count);
}

test "the program hands over its link and exits, and one with samples takes no notice" {
    const exe = @import("Sound.zig").test_helper orelse return error.SkipZigTest;
    const io = testing.io;
    var folder: Folder = try .init();
    defer folder.deinit();
    const root = try folder.tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var first = (try begin(io, root, null, .zero)).?;
    defer first.end();
    var inbox: Inbox = .{};
    try listenHere(&first, &inbox);
    // No display and no session bus, so that on Linux a guard that fails opens nothing for the user either.
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    for ([_]Text{ "LOCALAPPDATA", "XDG_DATA_HOME", "HOME" }) |name| try env.put(name, root);
    if (is_windows) try env.put("SystemRoot", "C:\\Windows");

    const Program = struct {
        fn run(argv: []const Text, map: *const std.process.Environ.Map, result: *anyerror!std.process.RunResult, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            result.* = std.process.run(gpa, testing.io, .{ .argv = argv, .environ_map = map });
        }
    };
    const link = "matrix:r/lobby:a.example";
    for ([_][]const Text{ &.{ exe, link }, &.{exe}, &.{ exe, "--preview", link } }, 0..) |argv, index| {
        const is_sample = index == 2;
        // Elsewhere it would open a window.
        if (is_sample and builtin.os.tag != .linux) break;
        var result: anyerror!std.process.RunResult = undefined;
        var done: std.atomic.Value(bool) = .init(false);
        const thread = try std.Thread.spawn(.{}, Program.run, .{ argv, &env, &result, &done });
        while (!done.load(.acquire)) {
            first.channel.?.serve(&first);
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        thread.join();
        const ran = try result;
        defer gpa.free(ran.stdout);
        defer gpa.free(ran.stderr);
        errdefer std.debug.print("{s}\n", .{ran.stderr});
        try testing.expectEqual(!is_sample, ran.term.success());
        try testing.expectEqual(@min(index + 1, 2), inbox.count);
        if (index == 0) try testing.expectEqualStrings(link, inbox.link.get().?);
        try testing.expect(std.mem.find(u8, ran.stderr, link) == null);
    }
    // It opened nothing there.
    var files = try folder.tmp.dir.openDir(io, "zatrix", .{ .iterate = true });
    defer files.close(io);
    var iterator = files.iterate();
    while (try iterator.next(io)) |file| try testing.expect(std.mem.startsWith(u8, file.name, "instance."));
}
