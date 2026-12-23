//! macOS secret store: one generic password item in the default, file-based keychain.
//!
//! The data protection keychain needs entitlements that unsigned releases do not have. The
//! file-based keychain never synchronizes to iCloud and ignores `kSecAttrAccessible`, so the
//! item is not marked device-only. It trusts the binary that created it: after an update of an
//! unsigned build, macOS asks the user before the new binary may use the item.
const std = @import("std");
const SecretStore = @import("SecretStore.zig");

/// The store of the item of `service`, which also names the schema of the Linux adapter.
pub fn store(service: [*:0]const u8) SecretStore {
    return .{ .ctx = @ptrCast(@constCast(service)), .vtable = &vtable };
}

/// `OSStatus` of a `SecItem` call. Values from Apple's `SecBase.h`.
const Status = enum(i32) {
    success = 0,
    user_canceled = -128,
    not_available = -25291,
    auth_failed = -25293,
    no_such_keychain = -25294,
    duplicate_item = -25299,
    item_not_found = -25300,
    no_default_keychain = -25307,
    interaction_not_allowed = -25308,
    missing_entitlement = -34018,
    _,
};

const Meaning = enum { ok, not_found, unavailable, failed };

fn meaning(status: Status) Meaning {
    return switch (status) {
        .success => .ok,
        .item_not_found => .not_found,
        .not_available, .no_default_keychain => .unavailable,
        else => .failed,
    };
}

const Ref = ?*const anyopaque;
const utf8: u32 = 0x08000100; // kCFStringEncodingUTF8

extern fn CFStringCreateWithCString(allocator: Ref, string: [*:0]const u8, encoding: u32) Ref;
extern fn CFDataCreateWithBytesNoCopy(allocator: Ref, bytes: [*]const u8, length: isize, bytes_deallocator: Ref) Ref;
extern fn CFDataGetBytePtr(data: Ref) [*]const u8;
extern fn CFDataGetLength(data: Ref) isize;
extern fn CFDictionaryCreate(allocator: Ref, keys: [*]const Ref, values: [*]const Ref, count: isize, key_callbacks: *const anyopaque, value_callbacks: *const anyopaque) Ref;
extern fn CFRelease(object: Ref) void;
extern fn SecItemAdd(attributes: Ref, result: ?*Ref) Status;
extern fn SecItemCopyMatching(query: Ref, result: ?*Ref) Status;
extern fn SecItemUpdate(query: Ref, attributes: Ref) Status;
extern fn SecItemDelete(query: Ref) Status;

/// An exported `CFTypeRef` constant of Security or CoreFoundation.
fn constant(comptime name: []const u8) Ref {
    return @extern(*const Ref, .{ .name = name }).*;
}

fn dictionary(keys: []const Ref, values: []const Ref) error{Failed}!Ref {
    return CFDictionaryCreate(
        null,
        keys.ptr,
        values.ptr,
        @intCast(keys.len),
        @extern(*const u8, .{ .name = "kCFTypeDictionaryKeyCallBacks" }),
        @extern(*const u8, .{ .name = "kCFTypeDictionaryValueCallBacks" }),
    ) orelse error.Failed;
}

/// The strings that identify the item.
const Item = struct {
    service: Ref,
    account: Ref,

    fn init(ctx: ?*anyopaque) error{Failed}!Item {
        const service = CFStringCreateWithCString(null, @ptrCast(ctx.?), utf8) orelse return error.Failed;
        errdefer CFRelease(service);
        const account = CFStringCreateWithCString(null, "primary", utf8) orelse return error.Failed;
        return .{ .service = service, .account = account };
    }

    fn deinit(self: Item) void {
        CFRelease(self.account);
        CFRelease(self.service);
    }

    /// Class, service, account, not synchronizable, then up to two more attributes.
    fn query(self: Item, extra_keys: []const Ref, extra_values: []const Ref) error{Failed}!Ref {
        var keys: [6]Ref = .{ constant("kSecClass"), constant("kSecAttrService"), constant("kSecAttrAccount"), constant("kSecAttrSynchronizable"), null, null };
        var values: [6]Ref = .{ constant("kSecClassGenericPassword"), self.service, self.account, constant("kCFBooleanFalse"), null, null };
        @memcpy(keys[4..][0..extra_keys.len], extra_keys);
        @memcpy(values[4..][0..extra_values.len], extra_values);
        const len = 4 + extra_keys.len;
        return dictionary(keys[0..len], values[0..len]);
    }
};

var mutex: std.Io.Mutex = .init;

/// The data that CoreFoundation returns is immutable, so only the copy of the caller is zeroed.
fn load(ctx: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!SecretStore.LoadOutcome {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const item = Item.init(ctx) catch return .failed;
    defer item.deinit();
    const query = item.query(
        &.{ constant("kSecReturnData"), constant("kSecMatchLimit") },
        &.{ constant("kCFBooleanTrue"), constant("kSecMatchLimitOne") },
    ) catch return .failed;
    defer CFRelease(query);

    var data: Ref = null;
    const status = SecItemCopyMatching(query, &data);
    defer if (data != null) CFRelease(data);
    switch (meaning(status)) {
        .ok => {},
        .not_found => return .empty,
        .unavailable => return .unavailable,
        .failed => return .failed,
    }
    if (data == null) return .failed;
    const length: usize = @intCast(CFDataGetLength(data));
    if (length == 0 or length > SecretStore.max_secret_bytes) return .failed;
    return .{ .found = try allocator.dupe(u8, CFDataGetBytePtr(data)[0..length]) };
}

/// Updates the item in place and adds it only if the keychain says there is none.
fn save(ctx: ?*anyopaque, io: std.Io, payload: []const u8) SecretStore.StoreError!void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const item = try Item.init(ctx);
    defer item.deinit();
    // Borrows `payload` instead of copying it, so there is no copy to zero.
    const data = CFDataCreateWithBytesNoCopy(null, payload.ptr, @intCast(payload.len), constant("kCFAllocatorNull")) orelse return error.Failed;
    defer CFRelease(data);
    const query = try item.query(&.{}, &.{});
    defer CFRelease(query);
    const changes = try dictionary(&.{constant("kSecValueData")}, &.{data});
    defer CFRelease(changes);

    var status = SecItemUpdate(query, changes);
    if (meaning(status) == .not_found) {
        const label = CFStringCreateWithCString(null, "Zatrix Matrix session", utf8) orelse return error.Failed;
        defer CFRelease(label);
        const attributes = try item.query(&.{ constant("kSecValueData"), constant("kSecAttrLabel") }, &.{ data, label });
        defer CFRelease(attributes);
        status = SecItemAdd(attributes, null);
    }
    switch (meaning(status)) {
        .ok => {},
        .unavailable => return error.Unavailable,
        .not_found, .failed => return error.Failed,
    }
}

fn clear(ctx: ?*anyopaque, io: std.Io) SecretStore.StoreError!void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const item = try Item.init(ctx);
    defer item.deinit();
    const query = try item.query(&.{}, &.{});
    defer CFRelease(query);
    switch (meaning(SecItemDelete(query))) {
        .ok, .not_found => {},
        .unavailable => return error.Unavailable,
        .failed => return error.Failed,
    }
}

const vtable: SecretStore.VTable = .{ .load = load, .save = save, .clear = clear };

test "only errSecItemNotFound reads as not found" {
    try std.testing.expectEqual(Meaning.ok, meaning(.success));
    try std.testing.expectEqual(Meaning.not_found, meaning(.item_not_found));
    for ([_]Status{ .not_available, .no_default_keychain }) |status| {
        try std.testing.expectEqual(Meaning.unavailable, meaning(status));
    }
    for ([_]Status{ .user_canceled, .auth_failed, .no_such_keychain, .duplicate_item, .interaction_not_allowed, .missing_entitlement, @fromBackingInt(@intCast(-50)) }) |status| {
        try std.testing.expectEqual(Meaning.failed, meaning(status));
    }
}
