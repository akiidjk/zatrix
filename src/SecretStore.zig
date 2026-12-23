const std = @import("std");
const builtin = @import("builtin");
const SecretStore = @This();
pub const keychain = @import("keychain.zig");
pub const dpapi = @import("dpapi.zig");
const gpa = std.heap.c_allocator;

pub const max_secret_bytes: usize = 64 * 1024;

pub const LoadOutcome = union(enum) {
    /// Caller owns the slice and must wipe it with `std.crypto.secureZero` before freeing.
    found: []u8,
    empty,
    unavailable,
    /// The OS store is present, but reading failed (for example, the keyring remained locked).
    failed,
};

pub const StoreError = error{
    Unavailable,
    Failed,
    InvalidPayload,
    OutOfMemory,
};

pub const VTable = struct {
    load: *const fn (ctx: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!LoadOutcome,
    save: *const fn (ctx: ?*anyopaque, io: std.Io, payload: []const u8) StoreError!void,
    clear: *const fn (ctx: ?*anyopaque, io: std.Io) StoreError!void,
};

ctx: ?*anyopaque = null,
vtable: *const VTable = &unavailable_vtable,

pub const unavailable: SecretStore = .{};

pub fn isAlwaysUnavailable(self: SecretStore) bool {
    return self.vtable == &unavailable_vtable;
}

/// The service of the session item in Secret Service and in the macOS Keychain.
const item_service = "org.zatrix.Session";

/// Returns the OS-protected credential backend when supported on this target.
/// On Linux, `has_session_bus` gates runtime loading of `libsecret-1.so.0` so headless
/// environments without a D-Bus session bus stay memory-only without spawning a bus daemon.
/// Windows keeps a protected file below `data_root`, which must outlive the store.
pub fn platform(has_session_bus: bool, data_root: *const []const u8) SecretStore {
    return switch (builtin.os.tag) {
        .linux => if (has_session_bus) .{ .vtable = &LinuxSecretService.vtable } else unavailable,
        .macos => keychain.store(item_service),
        .windows => dpapi.fileStore(dpapi.Dpapi, data_root),
        else => unavailable,
    };
}

pub fn load(self: SecretStore, io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!LoadOutcome {
    return self.vtable.load(self.ctx, io, allocator);
}

pub fn save(self: SecretStore, io: std.Io, payload: []const u8) StoreError!void {
    if (!isValidPayload(payload)) return error.InvalidPayload;
    return self.vtable.save(self.ctx, io, payload);
}

pub fn clear(self: SecretStore, io: std.Io) StoreError!void {
    return self.vtable.clear(self.ctx, io);
}

fn isValidPayload(payload: []const u8) bool {
    return payload.len > 0 and payload.len <= max_secret_bytes and std.mem.findScalar(u8, payload, 0) == null;
}

const unavailable_vtable: VTable = .{
    .load = struct {
        fn call(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator) error{OutOfMemory}!LoadOutcome {
            return .unavailable;
        }
    }.call,
    .save = struct {
        fn call(_: ?*anyopaque, _: std.Io, _: []const u8) StoreError!void {
            return error.Unavailable;
        }
    }.call,
    .clear = struct {
        fn call(_: ?*anyopaque, _: std.Io) StoreError!void {
            return error.Unavailable;
        }
    }.call,
};

/// Linux Secret Service adapter loaded via `dlopen` so builds require no link-time libsecret dependency.
const LinuxSecretService = if (builtin.os.tag == .linux) struct {
    const secret_service_open_session: c_int = 1 << 1;
    const secret_schema_none: c_int = 0;
    const default_collection: [*:0]const u8 = "default";
    const schema_name: [*:0]const u8 = item_service;
    const item_label: [*:0]const u8 = "Zatrix Matrix session";
    const attr_application: [*:0]const u8 = "application";
    const attr_slot: [*:0]const u8 = "slot";
    const val_application: [*:0]const u8 = "zatrix";
    const val_slot: [*:0]const u8 = "primary";

    const Api = struct {
        g_hash_table_new: *const fn (hash_func: *const anyopaque, key_equal_func: *const anyopaque) callconv(.c) ?*anyopaque,
        g_hash_table_insert: *const fn (table: *anyopaque, key: ?*anyopaque, value: ?*anyopaque) callconv(.c) c_int,
        g_hash_table_unref: *const fn (table: *anyopaque) callconv(.c) void,
        g_str_hash: *const anyopaque,
        g_str_equal: *const anyopaque,
        g_error_free: *const fn (err: *anyopaque) callconv(.c) void,
        g_object_unref: *const fn (obj: *anyopaque) callconv(.c) void,
        secret_schema_newv: *const fn (name: [*:0]const u8, flags: c_int, attributes: *anyopaque) callconv(.c) ?*anyopaque,
        secret_schema_unref: *const fn (schema: *anyopaque) callconv(.c) void,
        secret_service_get_sync: *const fn (flags: c_int, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?*anyopaque,
        secret_password_storev_sync: *const fn (schema: *anyopaque, attributes: *anyopaque, collection: ?[*:0]const u8, label: [*:0]const u8, password: [*:0]const u8, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) c_int,
        secret_password_lookupv: *const fn (schema: *anyopaque, attributes: *anyopaque, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) ?[*:0]u8,
        secret_password_clearv_sync: *const fn (schema: *anyopaque, attributes: *anyopaque, cancellable: ?*anyopaque, err: *?*anyopaque) callconv(.c) c_int,
        secret_password_free: *const fn (password: ?[*:0]u8) callconv(.c) void,
    };

    var mutex: std.Io.Mutex = .init;
    var state: enum { unknown, ready, absent } = .unknown;
    var api: Api = undefined;
    var libs: [3]?*anyopaque = .{ null, null, null };

    fn find(name: [*:0]const u8) ?*anyopaque {
        for (libs) |handle| {
            if (handle) |h| if (std.c.dlsym(h, name)) |sym| return sym;
        }
        return null;
    }

    fn ensureLoaded() bool {
        switch (state) {
            .ready => return true,
            .absent => return false,
            .unknown => {},
        }
        state = .absent;
        libs[0] = std.c.dlopen("libsecret-1.so.0", .{ .LAZY = true }) orelse return false;
        libs[1] = std.c.dlopen("libglib-2.0.so.0", .{ .LAZY = true });
        libs[2] = std.c.dlopen("libgobject-2.0.so.0", .{ .LAZY = true });
        inline for (@typeInfo(Api).@"struct".field_names) |field_name| {
            if (comptime std.mem.eql(u8, field_name, "secret_password_lookupv")) {
                const sym = find("secret_password_lookupv_nonpageable_sync") orelse
                    find("secret_password_lookupv_sync") orelse return false;
                api.secret_password_lookupv = @ptrCast(@alignCast(sym));
            } else {
                const sym = find(field_name) orelse return false;
                @field(api, field_name) = @ptrCast(@alignCast(sym));
            }
        }
        state = .ready;
        return true;
    }

    fn probeService() bool {
        var err: ?*anyopaque = null;
        const service = api.secret_service_get_sync(secret_service_open_session, null, &err);
        if (err) |e| api.g_error_free(e);
        if (service) |s| {
            api.g_object_unref(s);
            return true;
        }
        return false;
    }

    const Query = struct {
        schema: *anyopaque,
        attrs: *anyopaque,

        fn init() ?Query {
            const schema_attrs = api.g_hash_table_new(api.g_str_hash, api.g_str_equal) orelse return null;
            defer api.g_hash_table_unref(schema_attrs);
            // SECRET_SCHEMA_ATTRIBUTE_STRING is 0, which matches GINT_TO_POINTER(0) / null.
            _ = api.g_hash_table_insert(schema_attrs, @ptrCast(@constCast(attr_application)), null);
            _ = api.g_hash_table_insert(schema_attrs, @ptrCast(@constCast(attr_slot)), null);
            const schema = api.secret_schema_newv(schema_name, secret_schema_none, schema_attrs) orelse return null;
            errdefer api.secret_schema_unref(schema);

            const attrs = api.g_hash_table_new(api.g_str_hash, api.g_str_equal) orelse return null;
            _ = api.g_hash_table_insert(attrs, @ptrCast(@constCast(attr_application)), @ptrCast(@constCast(val_application)));
            _ = api.g_hash_table_insert(attrs, @ptrCast(@constCast(attr_slot)), @ptrCast(@constCast(val_slot)));
            return .{ .schema = schema, .attrs = attrs };
        }

        fn deinit(self: Query) void {
            api.g_hash_table_unref(self.attrs);
            api.secret_schema_unref(self.schema);
        }
    };

    fn loadImpl(_: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!LoadOutcome {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        if (!ensureLoaded() or !probeService()) return .unavailable;
        const q = Query.init() orelse return .failed;
        defer q.deinit();

        var err: ?*anyopaque = null;
        const raw = api.secret_password_lookupv(q.schema, q.attrs, null, &err);
        if (err) |e| {
            api.g_error_free(e);
            if (raw) |ptr| api.secret_password_free(ptr);
            return .failed;
        }
        const ptr = raw orelse return .empty;
        defer api.secret_password_free(ptr);
        const bytes = std.mem.span(ptr);
        if (bytes.len == 0 or bytes.len > max_secret_bytes) return .failed;
        return .{ .found = try allocator.dupe(u8, bytes) };
    }

    fn saveImpl(_: ?*anyopaque, io: std.Io, payload: []const u8) StoreError!void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        if (!ensureLoaded() or !probeService()) return error.Unavailable;
        const q = Query.init() orelse return error.Failed;
        defer q.deinit();

        const copy = try gpa.allocSentinel(u8, payload.len, 0);
        @memcpy(copy[0..payload.len], payload);
        defer {
            std.crypto.secureZero(u8, copy);
            gpa.free(copy);
        }
        var err: ?*anyopaque = null;
        const ok = api.secret_password_storev_sync(q.schema, q.attrs, default_collection, item_label, copy.ptr, null, &err);
        if (err) |e| {
            api.g_error_free(e);
            return error.Failed;
        }
        if (ok == 0) return error.Failed;
    }

    fn clearImpl(_: ?*anyopaque, io: std.Io) StoreError!void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        if (!ensureLoaded() or !probeService()) return error.Unavailable;
        const q = Query.init() orelse return error.Failed;
        defer q.deinit();

        var err: ?*anyopaque = null;
        _ = api.secret_password_clearv_sync(q.schema, q.attrs, null, &err);
        if (err) |e| {
            api.g_error_free(e);
            return error.Failed;
        }
    }

    const vtable: VTable = .{
        .load = loadImpl,
        .save = saveImpl,
        .clear = clearImpl,
    };
} else struct {
    const vtable: VTable = unavailable_vtable;
};

/// Thread-safe in-memory secret store for tests. Never touches OS keyrings.
pub const Fake = struct {
    allocator: std.mem.Allocator = gpa,
    mutex: std.Io.Mutex = .init,
    available: bool = true,
    fail_load: bool = false,
    fail_save: bool = false,
    fail_clear: bool = false,
    value: ?[]u8 = null,
    load_calls: usize = 0,
    save_calls: usize = 0,
    clear_calls: usize = 0,

    pub fn deinit(self: *Fake) void {
        if (self.value) |buf| {
            std.crypto.secureZero(u8, buf);
            self.allocator.free(buf);
            self.value = null;
        }
    }

    pub fn store(self: *Fake) SecretStore {
        return .{ .ctx = self, .vtable = &fake_vtable };
    }

    pub fn seed(self: *Fake, io: std.Io, payload: []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const copy = try self.allocator.dupe(u8, payload);
        if (self.value) |old| {
            std.crypto.secureZero(u8, old);
            self.allocator.free(old);
        }
        self.value = copy;
    }

    pub fn hasSaved(self: *Fake, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.value != null;
    }

    /// Caller owns the returned slice and must zero and free it with `allocator`.
    pub fn readCopyAlloc(self: *Fake, io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const current = self.value orelse return null;
        return try allocator.dupe(u8, current);
    }

    fn loadImpl(ctx: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!LoadOutcome {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.load_calls += 1;
        if (!self.available) return .unavailable;
        if (self.fail_load) return .failed;
        const current = self.value orelse return .empty;
        return .{ .found = try allocator.dupe(u8, current) };
    }

    fn saveImpl(ctx: ?*anyopaque, io: std.Io, payload: []const u8) StoreError!void {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.save_calls += 1;
        if (!self.available) return error.Unavailable;
        if (self.fail_save) return error.Failed;
        const copy = try self.allocator.dupe(u8, payload);
        if (self.value) |old| {
            std.crypto.secureZero(u8, old);
            self.allocator.free(old);
        }
        self.value = copy;
    }

    fn clearImpl(ctx: ?*anyopaque, io: std.Io) StoreError!void {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.clear_calls += 1;
        if (!self.available) return error.Unavailable;
        if (self.fail_clear) return error.Failed;
        if (self.value) |old| {
            std.crypto.secureZero(u8, old);
            self.allocator.free(old);
            self.value = null;
        }
    }

    const fake_vtable: VTable = .{
        .load = loadImpl,
        .save = saveImpl,
        .clear = clearImpl,
    };
};

test "unavailable store reports unavailable and refuses persistence" {
    const s = SecretStore.unavailable;
    try std.testing.expect(s.isAlwaysUnavailable());
    try std.testing.expect(try s.load(std.testing.io, std.testing.allocator) == .unavailable);
    try std.testing.expectError(error.Unavailable, s.save(std.testing.io, "synthetic"));
    try std.testing.expectError(error.Unavailable, s.clear(std.testing.io));
}

test "fake secret store saves, overwrites, clears and rejects invalid payloads" {
    var fake: Fake = .{ .allocator = std.testing.allocator };
    defer fake.deinit();
    const s = fake.store();
    const io = std.testing.io;

    try std.testing.expect(try s.load(io, std.testing.allocator) == .empty);
    try std.testing.expectError(error.InvalidPayload, s.save(io, ""));
    try std.testing.expectError(error.InvalidPayload, s.save(io, "bad\x00token"));

    try s.save(io, "first-secret");
    switch (try s.load(io, std.testing.allocator)) {
        .found => |buf| {
            defer {
                std.crypto.secureZero(u8, buf);
                std.testing.allocator.free(buf);
            }
            try std.testing.expectEqualStrings("first-secret", buf);
        },
        else => return error.ExpectedFound,
    }

    try s.save(io, "rotated-secret");
    const peek = (try fake.readCopyAlloc(io, std.testing.allocator)).?;
    defer {
        std.crypto.secureZero(u8, peek);
        std.testing.allocator.free(peek);
    }
    try std.testing.expectEqualStrings("rotated-secret", peek);

    try s.clear(io);
    try std.testing.expect(!fake.hasSaved(io));
    try std.testing.expect(try s.load(io, std.testing.allocator) == .empty);

    fake.fail_save = true;
    try std.testing.expectError(error.Failed, s.save(io, "blocked"));
    fake.available = false;
    try std.testing.expect(try s.load(io, std.testing.allocator) == .unavailable);
    try std.testing.expectError(error.Unavailable, s.clear(io));
}

test {
    _ = keychain;
    _ = dpapi;
}
