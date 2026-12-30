//! The media engine of a build with `-Dcalls=native`: a client of the program `zatrix-rtc-peer`, which
//! has WebRTC, the devices and the media sockets. A crash of it ends a call and not the app.
//!
//! The helper starts with the first command that needs it. Messages go over its standard input and
//! output (see `Protocol`), and pictures through memory that both share. It learns TURN credentials,
//! session descriptions and the token for a call server, but no Matrix access token.
//!
//! Without the helper every command is `error.Unavailable`.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const MediaEngine = @import("MediaEngine.zig");
const FrameMailbox = @import("FrameMailbox.zig");
const Protocol = @import("Protocol.zig");
const NativeEngine = @This();
const Text = []const u8;
const Io = std.Io;
const Event = MediaEngine.Event;
const Error = MediaEngine.Error;
/// Wipes what it frees: messages have credentials and addresses.
const gpa = @import("../session.zig").zeroing_gpa;

pub const is_built = build_options.calls_native;
const helper_name = "zatrix-rtc-peer" ++ builtin.os.tag.exeFileExt(builtin.cpu.arch);
const max_out = 256;
const max_in = 512;

const Queued = struct { arena: std.heap.ArenaAllocator, event: Event };

const Helper = struct {
    child: std.process.Child,
    memory: Io.File.MemoryMap,
    reading: Io.Future(void),
    writing: Io.Future(void),
};

io: Io,
/// Null if there is none. Borrowed.
path: ?Text = null,
wake: MediaEngine.Wake = .{},
helper: ?Helper = null,
mailboxes: [FrameMailbox.shared_count]FrameMailbox = undefined,
drained: std.ArrayList(std.heap.ArenaAllocator) = .empty,
is_closed: bool = false,

// Shared with the two tasks.
mutex: Io.Mutex = .init,
has_out: Io.Condition = .init,
has_room: Io.Condition = .init,
out: std.ArrayList([]u8) = .empty,
in: std.ArrayList(Queued) = .empty,
/// Of the last call, for when the helper ends.
session: ?MediaEngine.SessionId = null,
is_dead: bool = false,

/// For `Controller.Opener`. Starts nothing yet.
pub fn open(ctx: *anyopaque, io: Io, wake: MediaEngine.Wake) ?MediaEngine {
    const self: *NativeEngine = @ptrCast(@alignCast(ctx));
    if (self.path == null) return null;
    self.io = io;
    self.wake = wake;
    self.is_closed = false;
    return self.engine();
}

/// The helper beside this program. Null if this build has none. The caller frees it.
pub fn findHelper(io: Io, allocator: std.mem.Allocator) ?[]u8 {
    if (!is_built) return null;
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const own = buffer[0 .. std.process.executablePath(io, &buffer) catch return null];
    const path = std.fs.path.join(allocator, &.{ std.fs.path.dirname(own) orelse return null, helper_name }) catch return null;
    Io.Dir.cwd().access(io, path, .{}) catch {
        allocator.free(path);
        return null;
    };
    return path;
}

pub fn engine(self: *NativeEngine) MediaEngine {
    return .{ .ctx = self, .vtable = &.{ .submit = submit, .drain = drain, .acquire = acquire, .shutdown = shutdown } };
}

pub fn deinit(self: *NativeEngine) void {
    self.is_closed = true;
    self.stop();
    self.drained.deinit(gpa);
    self.out.deinit(gpa);
    self.in.deinit(gpa);
}

fn submit(ctx: *anyopaque, command: MediaEngine.Command) Error!void {
    const self: *NativeEngine = @ptrCast(@alignCast(ctx));
    if (self.is_closed) return error.Closed;
    if (self.path == null) return error.Unavailable;
    // The helper cannot encrypt media, and must not look as if it did.
    if (command == .install_media_key) return error.Unavailable;
    self.mutex.lockUncancelable(self.io);
    const is_dead = self.is_dead;
    self.mutex.unlock(self.io);
    if (self.helper == null or is_dead) switch (command) {
        .enumerate, .select_device, .preview, .open_peer, .connect_sfu => {
            self.stop();
            // Before there is a helper, as one that ends at once has to end this call.
            self.follow(command);
            try self.start();
        },
        else => return error.Closed,
    };
    const bytes = Protocol.encode(gpa, command) catch |err| return switch (err) {
        error.InvalidMessage => error.InvalidCommand,
        error.OutOfMemory => error.OutOfMemory,
    };
    errdefer gpa.free(bytes);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.out.items.len >= max_out) return error.QueueFull;
    try self.out.append(gpa, bytes);
    self.follow(command);
    self.has_out.signal(self.io);
}

/// Remembers the call that `command` starts or ends.
fn follow(self: *NativeEngine, command: MediaEngine.Command) void {
    switch (command) {
        .open_peer => |peer| self.session = peer.session,
        .connect_sfu => |sfu| self.session = sfu.session,
        .preview => |wanted| self.session = if (wanted.enabled) 0 else null,
        .close, .disconnect_sfu => self.session = null,
        else => {},
    }
}

fn drain(ctx: *anyopaque, out: []Event) usize {
    const self: *NativeEngine = @ptrCast(@alignCast(ctx));
    self.forgetDrained();
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var taken: usize = 0;
    while (taken < out.len and self.in.items.len > 0) : (taken += 1) {
        self.drained.ensureUnusedCapacity(gpa, 1) catch break;
        const item = self.in.orderedRemove(0);
        self.drained.appendAssumeCapacity(item.arena);
        out[taken] = item.event;
    }
    if (taken > 0) self.has_room.signal(self.io);
    return taken;
}

fn acquire(ctx: *anyopaque, track: MediaEngine.TrackId) ?MediaEngine.FrameLease {
    const self: *NativeEngine = @ptrCast(@alignCast(ctx));
    const index: usize = @intCast(track & 0xff);
    if (self.helper == null or index >= FrameMailbox.shared_count) return null;
    return self.mailboxes[index].acquire(track);
}

fn shutdown(ctx: *anyopaque, _: Io) void {
    const self: *NativeEngine = @ptrCast(@alignCast(ctx));
    self.is_closed = true;
    self.stop();
}

fn start(self: *NativeEngine) Error!void {
    if (builtin.os.tag != .linux) return error.Unavailable;
    const io = self.io;
    // `std.process.spawn` of Zig 0.17.1 does not reap the child whose exec fails, so it must not get that far.
    Io.Dir.cwd().access(io, self.path.?, .{ .execute = true }) catch return error.Unavailable;
    const file = sharedFile(io, FrameMailbox.shared_len) catch return error.Unavailable;
    defer file.close(io);
    var memory = file.createMemoryMap(io, .{ .len = FrameMailbox.shared_len, .populate = false }) catch return error.OutOfMemory;
    errdefer memory.destroy(io);
    self.mailboxes = FrameMailbox.initShared(@alignCast(memory.memory[0..FrameMailbox.shared_len]));
    var version_text: [8]u8 = undefined;
    var handle_text: [24]u8 = undefined;
    var child = std.process.spawn(io, .{
        .argv = &.{
            self.path.?,
            std.fmt.bufPrint(&version_text, "{d}", .{Protocol.version}) catch unreachable,
            std.fmt.bufPrint(&handle_text, "{d}", .{file.handle}) catch unreachable,
        },
        .stdin = .pipe,
        .stdout = .pipe,
        // A log of WebRTC has the addresses of both sides.
        .stderr = .ignore,
        .inherit_files = &.{file},
    }) catch return error.Unavailable;
    errdefer child.kill(io);
    self.is_dead = false;
    const output = child.stdout.?;
    const input = child.stdin.?;
    var reading = io.concurrent(readAll, .{ self, output }) catch return error.Unavailable;
    errdefer reading.cancel(io);
    const writing = io.concurrent(writeAll, .{ self, input }) catch return error.Unavailable;
    self.helper = .{ .child = child, .memory = memory, .reading = reading, .writing = writing };
}

/// Memory without a name that a helper can get, and not make smaller under the app.
fn sharedFile(io: Io, len: usize) !Io.File {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            const file: Io.File = .{ .handle = try std.posix.memfd_create("zatrix-frames", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING), .flags = .{ .nonblocking = false } };
            errdefer file.close(io);
            try file.setLength(io, len);
            const seals = linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL;
            if (linux.errno(linux.fcntl(file.handle, linux.F.ADD_SEALS, seals)) != .SUCCESS) return error.Unavailable;
            return file;
        },
        // ponytail: macOS needs shm_open and Windows an inherited section. Add them with their helpers.
        else => return error.Unavailable,
    }
}

/// Ends the helper at once, and with it all capture. Then nothing else uses the shared memory.
fn stop(self: *NativeEngine) void {
    const io = self.io;
    if (self.helper) |*helper| {
        if (builtin.os.tag != .windows) if (helper.child.id) |id| std.posix.kill(id, .KILL) catch {};
        helper.reading.cancel(io);
        helper.writing.cancel(io);
        helper.child.kill(io);
        for (&self.mailboxes) |*mailbox| wipeUsed(mailbox);
        helper.memory.destroy(io);
        self.helper = null;
    }
    for (self.out.items) |bytes| gpa.free(bytes);
    self.out.clearRetainingCapacity();
    for (self.in.items) |*item| item.arena.deinit();
    self.in.clearRetainingCapacity();
    self.forgetDrained();
    self.session = null;
}

/// Leaves alone pages that never had a picture, which would only then use memory.
fn wipeUsed(mailbox: *FrameMailbox) void {
    const slots: *const [FrameMailbox.slot_count * @sizeOf(FrameMailbox.Slot)]u8 = @ptrCast(mailbox.memory.ptr);
    if (!std.mem.allEqual(u8, slots, 0)) mailbox.wipe();
}

fn forgetDrained(self: *NativeEngine) void {
    for (self.drained.items) |arena| arena.deinit();
    self.drained.clearRetainingCapacity();
}

fn writeAll(self: *NativeEngine, input: Io.File) void {
    const io = self.io;
    while (true) {
        const bytes = blk: {
            self.mutex.lock(io) catch return;
            defer self.mutex.unlock(io);
            while (self.out.items.len == 0) self.has_out.wait(io, &self.mutex) catch return;
            break :blk self.out.orderedRemove(0);
        };
        defer gpa.free(bytes);
        // The reader finds out that the helper is gone.
        input.writeStreamingAll(io, bytes) catch return;
    }
}

fn readAll(self: *NativeEngine, output: Io.File) void {
    self.readMessages(output) catch |err| if (err == error.Canceled) return;
    self.mutex.lockUncancelable(self.io);
    self.is_dead = true;
    const session = self.session;
    self.mutex.unlock(self.io);
    // A call must not look as if it went on.
    if (session) |id| self.push(.{ .arena = .init(gpa), .event = .{ .failed = .{ .session = id, .reason = .unavailable } } }) catch {};
}

fn readMessages(self: *NativeEngine, output: Io.File) !void {
    var is_known = false;
    while (true) {
        var bytes: [Protocol.header_len]u8 = undefined;
        try self.readExactly(output, &bytes);
        const header = try Protocol.header(&bytes);
        if (!is_known) {
            if (header.kind != .hello or header.len != 0) return error.InvalidMessage;
            is_known = true;
            continue;
        }
        if (header.kind != .event) return error.InvalidMessage;
        const payload = try gpa.alloc(u8, header.len);
        defer gpa.free(payload);
        try self.readExactly(output, payload);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const event = Protocol.decode(Event, arena.allocator(), header.tag, payload) catch |err| {
            arena.deinit();
            return err;
        };
        try self.push(.{ .arena = arena, .event = event });
    }
}

fn readExactly(self: *NativeEngine, output: Io.File, buffer: []u8) !void {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const n = try output.readStreaming(self.io, &.{buffer[filled..]});
        if (n == 0) return error.EndOfStream;
        filled += n;
    }
}

/// Takes the item. Waits while the owner is behind, which slows the helper down.
fn push(self: *NativeEngine, item: Queued) !void {
    {
        errdefer item.arena.deinit();
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        while (self.in.items.len >= max_in) try self.has_room.wait(self.io, &self.mutex);
        try self.in.append(gpa, item);
    }
    self.wake.call();
}
