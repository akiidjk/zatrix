//! Windows secret store: one DPAPI-protected file, `<data root>/zatrix/session.dpapi`.
//!
//! Credential Manager is not used because it caps a credential at 2560 bytes
//! (`CRED_MAX_CREDENTIAL_BLOB_SIZE`) and Matrix puts no limit on access or refresh tokens.
const std = @import("std");
const SecretStore = @import("SecretStore.zig");
const gpa = std.heap.c_allocator;

/// Room for the DPAPI header and padding around the largest payload.
const max_sealed_bytes = SecretStore.max_secret_bytes + 4096;

/// File handling, apart from the cipher so that it is testable on every system. `cipher` has
/// `protect` and `unprotect`, each returning memory owned by the given allocator.
/// The store borrows `data_root`, which must outlive it.
pub fn fileStore(comptime cipher: type, data_root: *const []const u8) SecretStore {
    return .{ .ctx = @ptrCast(@constCast(data_root)), .vtable = &FileStore(cipher).vtable };
}

fn FileStore(comptime cipher: type) type {
    return struct {
        const vtable: SecretStore.VTable = .{ .load = load, .save = save, .clear = clear };

        var mutex: std.Io.Mutex = .init;

        fn filePath(ctx: ?*anyopaque) error{ Unavailable, OutOfMemory }![]u8 {
            const root: *const []const u8 = @ptrCast(@alignCast(ctx.?));
            if (!std.fs.path.isAbsolute(root.*)) return error.Unavailable;
            return std.fs.path.join(gpa, &.{ root.*, "zatrix", "session.dpapi" });
        }

        fn load(ctx: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!SecretStore.LoadOutcome {
            const path = filePath(ctx) catch |err| switch (err) {
                error.Unavailable => return .unavailable,
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer gpa.free(path);
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);

            const sealed = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_sealed_bytes + 1)) catch |err| switch (err) {
                error.FileNotFound => return .empty,
                error.OutOfMemory => return error.OutOfMemory,
                else => return .failed,
            };
            defer gpa.free(sealed);
            const plain = cipher.unprotect(gpa, sealed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Failed => return .failed,
            };
            defer {
                std.crypto.secureZero(u8, plain);
                gpa.free(plain);
            }
            if (plain.len == 0 or plain.len > SecretStore.max_secret_bytes) return .failed;
            return .{ .found = try allocator.dupe(u8, plain) };
        }

        /// Replaces the file atomically, so a failure leaves the previous record in place.
        fn save(ctx: ?*anyopaque, io: std.Io, payload: []const u8) SecretStore.StoreError!void {
            const path = try filePath(ctx);
            defer gpa.free(path);
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);

            const sealed = try cipher.protect(gpa, payload);
            defer gpa.free(sealed);
            write(io, path, sealed) catch return error.Failed;
        }

        fn write(io: std.Io, path: []const u8, sealed: []const u8) !void {
            var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
            defer file.deinit(io);
            try file.file.writeStreamingAll(io, sealed);
            try file.file.sync(io);
            try file.replace(io);
        }

        fn clear(ctx: ?*anyopaque, io: std.Io) SecretStore.StoreError!void {
            const path = try filePath(ctx);
            defer gpa.free(path);
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);

            std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return error.Failed,
            };
        }
    };
}

/// Data protection of the current Windows user (`dpapi.h`). Output memory is zeroed and freed
/// with `LocalFree` after it is copied.
pub const Dpapi = struct {
    const DataBlob = extern struct { len: u32, data: ?[*]u8 };
    const ui_forbidden: u32 = 0x1; // CRYPTPROTECT_UI_FORBIDDEN

    extern "crypt32" fn CryptProtectData(input: *const DataBlob, description: ?[*:0]const u16, entropy: ?*const DataBlob, reserved: ?*anyopaque, prompt: ?*anyopaque, flags: u32, output: *DataBlob) callconv(.winapi) i32;
    extern "crypt32" fn CryptUnprotectData(input: *const DataBlob, description: ?*?[*:0]u16, entropy: ?*const DataBlob, reserved: ?*anyopaque, prompt: ?*anyopaque, flags: u32, output: *DataBlob) callconv(.winapi) i32;
    extern "kernel32" fn LocalFree(memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;

    pub fn protect(allocator: std.mem.Allocator, plain: []const u8) error{ OutOfMemory, Failed }![]u8 {
        // The input is declared mutable but is only read.
        const input: DataBlob = .{ .len = @intCast(plain.len), .data = @constCast(plain.ptr) };
        var output: DataBlob = .{ .len = 0, .data = null };
        if (CryptProtectData(&input, null, null, null, null, ui_forbidden, &output) == 0) return error.Failed;
        return take(allocator, output);
    }

    pub fn unprotect(allocator: std.mem.Allocator, sealed: []const u8) error{ OutOfMemory, Failed }![]u8 {
        const input: DataBlob = .{ .len = @intCast(sealed.len), .data = @constCast(sealed.ptr) };
        var output: DataBlob = .{ .len = 0, .data = null };
        if (CryptUnprotectData(&input, null, null, null, null, ui_forbidden, &output) == 0) return error.Failed;
        return take(allocator, output);
    }

    fn take(allocator: std.mem.Allocator, output: DataBlob) error{ OutOfMemory, Failed }![]u8 {
        const data = output.data orelse return error.Failed;
        const bytes = data[0..output.len];
        defer {
            std.crypto.secureZero(u8, bytes);
            _ = LocalFree(data);
        }
        return allocator.dupe(u8, bytes);
    }
};

/// Stands in for DPAPI in tests: XOR with a one-byte header that `unprotect` checks.
const TestCipher = struct {
    fn protect(allocator: std.mem.Allocator, plain: []const u8) error{ OutOfMemory, Failed }![]u8 {
        const out = try allocator.alloc(u8, plain.len + 1);
        out[0] = 'S';
        for (out[1..], plain) |*o, p| o.* = p ^ 0x5a;
        return out;
    }

    fn unprotect(allocator: std.mem.Allocator, sealed: []const u8) error{ OutOfMemory, Failed }![]u8 {
        if (sealed.len == 0 or sealed[0] != 'S') return error.Failed;
        const out = try allocator.alloc(u8, sealed.len - 1);
        for (out, sealed[1..]) |*o, s| o.* = s ^ 0x5a;
        return out;
    }
};

fn expectFound(store: SecretStore, expected: []const u8) !void {
    const outcome = try store.load(std.testing.io, std.testing.allocator);
    if (outcome != .found) return error.ExpectedFound;
    defer std.testing.allocator.free(outcome.found);
    try std.testing.expectEqualStrings(expected, outcome.found);
}

test "file store saves, replaces and clears a large record without writing it in clear" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root: []const u8 = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    const store: SecretStore = fileStore(TestCipher, &root);

    try std.testing.expect(try store.load(io, std.testing.allocator) == .empty);
    try store.clear(io);
    try store.save(io, "first-secret");
    try expectFound(store, "first-secret");

    const oversize: [SecretStore.max_secret_bytes + 1]u8 = @splat('t');
    const long = oversize[1..];
    try store.save(io, long);
    try expectFound(store, long);
    try std.testing.expectError(error.InvalidPayload, store.save(io, &oversize));
    try expectFound(store, long);

    const raw = try tmp.dir.readFileAlloc(io, "zatrix/session.dpapi", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "tttt") == null);

    try store.clear(io);
    try std.testing.expect(try store.load(io, std.testing.allocator) == .empty);
}

test "file store never reports an unreadable record as empty" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root: []const u8 = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    const store: SecretStore = fileStore(TestCipher, &root);
    try tmp.dir.createDirPath(io, "zatrix");

    const huge: [max_sealed_bytes + 1]u8 = @splat('S');
    for ([_][]const u8{ "", "not sealed", "S", &huge }) |damaged| {
        try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/session.dpapi", .data = damaged });
        try std.testing.expect(try store.load(io, std.testing.allocator) == .failed);
    }

    // A directory in place of the file cannot be read or removed.
    try tmp.dir.deleteFile(io, "zatrix/session.dpapi");
    try tmp.dir.createDirPath(io, "zatrix/session.dpapi");
    try std.testing.expect(try store.load(io, std.testing.allocator) == .failed);
    try std.testing.expectError(error.Failed, store.clear(io));
    try std.testing.expectError(error.Failed, store.save(io, "synthetic"));
}

test "file store without an absolute data root is unavailable" {
    const io = std.testing.io;
    for ([_][]const u8{ "", "relative/root" }) |root| {
        var borrowed = root;
        const store: SecretStore = fileStore(TestCipher, &borrowed);
        try std.testing.expect(try store.load(io, std.testing.allocator) == .unavailable);
        try std.testing.expectError(error.Unavailable, store.save(io, "synthetic"));
        try std.testing.expectError(error.Unavailable, store.clear(io));
    }
}
