const std = @import("std");
const builtin = @import("builtin");
const SecretStore = @import("SecretStore.zig");

/// Opt-in live integration probe of the OS secret store (`zig build test-secret-store`).
/// Uses synthetic data only, never logs secret payloads, and never touches the item of the app:
/// Linux runs in an isolated keyring (`src/secret_store_test.sh`), macOS uses its own service
/// name, and Windows its own temporary data root.
pub fn main(init: std.process.Init) !void {
    switch (builtin.os.tag) {
        .linux => try linux(init),
        .macos => {
            const store = SecretStore.keychain.store("org.zatrix.SecretStoreTest");
            try store.clear(init.io); // Left over if an earlier run was killed.
            defer store.clear(init.io) catch {};
            try exercise(store, init.io, init.gpa);
        },
        .windows => try windows(init),
        else => return error.UnsupportedSystem,
    }
}

fn linux(init: std.process.Init) !void {
    const env = init.environ_map;
    if (!std.mem.eql(u8, env.get("ZATRIX_SECRET_STORE_ISOLATED") orelse "", "1")) {
        return error.RefusingUnisolatedRun;
    }
    const isolated_root = env.get("ZATRIX_SECRET_STORE_ISOLATED_DIR") orelse return error.MissingIsolatedDir;
    if (isolated_root.len == 0 or !std.fs.path.isAbsolute(isolated_root)) return error.InvalidIsolatedDir;
    for ([_][]const u8{ "HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR" }) |key| {
        const val = env.get(key) orelse return error.MissingIsolatedEnv;
        if (!std.mem.startsWith(u8, val, isolated_root)) return error.UnisolatedEnvPath;
    }
    const bus = env.get("DBUS_SESSION_BUS_ADDRESS") orelse return error.MissingSessionBus;
    if (bus.len == 0) return error.MissingSessionBus;

    const io = init.io;
    const allocator = init.gpa;
    const root: []const u8 = isolated_root;

    // Headless bus gate must stay unavailable when no session bus is reported.
    const gated = SecretStore.platform(false, &root);
    if (!gated.isAlwaysUnavailable()) return error.ExpectedUnavailableWhenGated;

    const store = SecretStore.platform(true, &root);
    if (store.isAlwaysUnavailable()) return error.ExpectedLinuxStore;
    try exercise(store, io, allocator);

    const keyrings_dir = try std.fs.path.join(allocator, &.{ env.get("XDG_DATA_HOME").?, "keyrings" });
    defer allocator.free(keyrings_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, keyrings_dir, .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    var file_count: usize = 0;
    while (try iter.next(io)) |entry| {
        if (entry.kind == .file) file_count += 1;
    }
    if (file_count == 0) return error.ExpectedIsolatedKeyringFile;
}

fn windows(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;
    var random: [8]u8 = undefined;
    io.random(&random);
    const name = try std.fmt.allocPrint(allocator, "zatrix-secret-store-probe-{x}", .{&random});
    defer allocator.free(name);
    const temp = init.environ_map.get("TEMP") orelse return error.MissingTempDir;
    const root: []const u8 = try std.fs.path.join(allocator, &.{ temp, name });
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const store = SecretStore.platform(false, &root);
    if (store.isAlwaysUnavailable()) return error.ExpectedWindowsStore;
    try exercise(store, io, allocator);

    // A file that DPAPI cannot open is a failure, not an empty store.
    const file = try std.fs.path.join(allocator, &.{ root, "zatrix", "session.dpapi" });
    defer allocator.free(file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "not a protected blob" });
    if (try store.load(io, allocator) != .failed) return error.ExpectedFailedForDamagedFile;
}

/// Empty, save, load, replace with a record over 2560 bytes, then clear twice.
fn exercise(store: SecretStore, io: std.Io, allocator: std.mem.Allocator) !void {
    try expectEmpty(store, io, allocator);

    if (store.save(io, "")) |_| return error.ExpectedInvalidPayload else |err| if (err != error.InvalidPayload) return err;
    if (store.save(io, "bad\x00value")) |_| return error.ExpectedInvalidPayload else |err| if (err != error.InvalidPayload) return err;

    const payload_1 =
        \\{"v":1,"base_url":"https://matrix.example.invalid","user_id":"@synthetic:example.invalid","device_id":"SYNTHDEV1","access_token":"synthetic_access_v1","refresh_token":"synthetic_refresh_v1"}
    ;
    try store.save(io, payload_1);
    try expectFound(store, io, allocator, payload_1);

    const long_token: [8192]u8 = @splat('s');
    const payload_2 = "{\"v\":1,\"access_token\":\"" ++ long_token ++ "\"}";
    try store.save(io, payload_2);
    try expectFound(store, io, allocator, payload_2);

    try store.clear(io);
    try expectEmpty(store, io, allocator);
    try store.clear(io);
}

fn expectEmpty(store: SecretStore, io: std.Io, allocator: std.mem.Allocator) !void {
    switch (try store.load(io, allocator)) {
        .empty => {},
        .found => |buf| {
            std.crypto.secureZero(u8, buf);
            allocator.free(buf);
            return error.ExpectedEmptyStore;
        },
        .unavailable => return error.SecretStoreUnavailable,
        .failed => return error.SecretStoreFailed,
    }
}

fn expectFound(store: SecretStore, io: std.Io, allocator: std.mem.Allocator, expected: []const u8) !void {
    switch (try store.load(io, allocator)) {
        .found => |buf| {
            defer {
                std.crypto.secureZero(u8, buf);
                allocator.free(buf);
            }
            if (!std.mem.eql(u8, buf, expected)) return error.PayloadMismatch;
        },
        else => return error.ExpectedSavedPayload,
    }
}
