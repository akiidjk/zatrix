const std = @import("std");
const builtin = @import("builtin");
const SecretStore = @import("SecretStore.zig");

/// Opt-in live Linux Secret Service integration probe.
/// Refuses to run unless launched inside an isolated temporary HOME/XDG/D-Bus environment
/// (via `src/secret_store_test.sh` / `zig build test-secret-store`). Uses synthetic data only
/// and never logs secret payloads.
pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag != .linux) return error.LinuxOnly;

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

    // Headless bus gate must stay unavailable when no session bus is reported.
    const gated = SecretStore.platform(false);
    if (!gated.isAlwaysUnavailable()) return error.ExpectedUnavailableWhenGated;

    const store = SecretStore.platform(true);
    if (store.isAlwaysUnavailable()) return error.ExpectedLinuxStore;

    // 1. Fresh isolated keyring starts empty.
    switch (try store.load(io, allocator)) {
        .empty => {},
        .found => |buf| {
            std.crypto.secureZero(u8, buf);
            allocator.free(buf);
            return error.ExpectedEmptyInitialKeyring;
        },
        .unavailable => return error.SecretServiceUnavailable,
        .failed => return error.SecretServiceFailed,
    }

    // 2. Save synthetic v1 payload, verify isolated keyring files were created, and read it back.
    if (store.save(io, "")) |_| return error.ExpectedInvalidPayload else |err| if (err != error.InvalidPayload) return err;
    if (store.save(io, "bad\x00value")) |_| return error.ExpectedInvalidPayload else |err| if (err != error.InvalidPayload) return err;

    const payload_1 =
        \\{"v":1,"base_url":"https://matrix.example.invalid","user_id":"@synthetic:example.invalid","device_id":"SYNTHDEV1","access_token":"synthetic_access_v1","refresh_token":"synthetic_refresh_v1"}
    ;
    try store.save(io, payload_1);
    {
        const xdg_data = env.get("XDG_DATA_HOME").?;
        const keyrings_dir = try std.fs.path.join(allocator, &.{ xdg_data, "keyrings" });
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
    switch (try store.load(io, allocator)) {
        .found => |buf| {
            defer {
                std.crypto.secureZero(u8, buf);
                allocator.free(buf);
            }
            if (!std.mem.eql(u8, buf, payload_1)) return error.InitialPayloadMismatch;
        },
        else => return error.ExpectedSavedPayload,
    }

    // 3. Replace with rotated synthetic payload and verify the updated bytes are returned.
    const payload_2 =
        \\{"v":1,"base_url":"https://matrix.example.invalid","user_id":"@synthetic:example.invalid","device_id":"SYNTHDEV1","access_token":"synthetic_access_v2","refresh_token":"synthetic_refresh_v2"}
    ;
    try store.save(io, payload_2);
    switch (try store.load(io, allocator)) {
        .found => |buf| {
            defer {
                std.crypto.secureZero(u8, buf);
                allocator.free(buf);
            }
            if (!std.mem.eql(u8, buf, payload_2)) return error.ReplacedPayloadMismatch;
        },
        else => return error.ExpectedReplacedPayload,
    }

    // 4. Clear removes the stored item and stays idempotent when called again.
    try store.clear(io);
    switch (try store.load(io, allocator)) {
        .empty => {},
        .found => |buf| {
            std.crypto.secureZero(u8, buf);
            allocator.free(buf);
            return error.ExpectedEmptyAfterClear;
        },
        .unavailable => return error.SecretServiceUnavailable,
        .failed => return error.SecretServiceFailed,
    }
    try store.clear(io);
}
