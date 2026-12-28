//! Builds the library of this folder with Cargo and copies it into the cache of Zig. `build.zig` asks
//! `resolve` what to build and runs `main` on the host. Follows `crypto/build_ffi.zig` of the SDK.
const std = @import("std");

pub const Spec = struct {
    rust_target: []const u8,
    library: []const u8,
    /// What Windows links against.
    import_library: ?[]const u8 = null,
    rpaths: []const []const u8 = &.{},
    /// So that the program finds the library through `rpaths`.
    link_arg: []const u8 = "",
};

pub const unsupported = "-Dmath=true needs a native x86_64 or aarch64 build for Linux with glibc, macOS or Windows";

pub fn resolve(host: std.Target, target: std.Target) ?Spec {
    if (host.os.tag != target.os.tag or host.cpu.arch != target.cpu.arch) return null;
    const is_arm = switch (target.cpu.arch) {
        .x86_64 => false,
        .aarch64 => true,
        else => return null,
    };
    return switch (target.os.tag) {
        .linux => if (host.abi != .gnu or target.abi != .gnu) null else .{
            .rust_target = if (is_arm) "aarch64-unknown-linux-gnu" else "x86_64-unknown-linux-gnu",
            .library = "libzatrix_math.so",
            .rpaths = &.{ "$ORIGIN", "$ORIGIN/../lib" },
            .link_arg = "link-arg=-Wl,-soname,libzatrix_math.so",
        },
        .macos => .{
            .rust_target = if (is_arm) "aarch64-apple-darwin" else "x86_64-apple-darwin",
            .library = "libzatrix_math.dylib",
            .rpaths = &.{ "@loader_path", "@loader_path/../lib" },
            .link_arg = "link-arg=-Wl,-install_name,@rpath/libzatrix_math.dylib",
        },
        // Rust has the ABI of MSVC there and Zig that of GNU. In C, calls are the same.
        .windows => .{
            .rust_target = if (is_arm) "aarch64-pc-windows-msvc" else "x86_64-pc-windows-msvc",
            .library = "zatrix_math.dll",
            .import_library = "zatrix_math.dll.lib",
        },
        else => null,
    };
}

/// Arguments: the target of Rust, `dev` or `release`, an argument for the linker or nothing, the folder
/// of the cache, and then for each library its name and where it goes. Runs in the folder of the crate.
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 7 or args.len % 2 == 0) return error.InvalidArguments;
    const profile = args[2];
    const target_dir = try std.fs.path.join(a, &.{ args[4], "zatrix-math-cargo" });
    const cargo = [_][]const u8{
        "cargo",     "rustc", "--quiet",  "--locked", "--lib",
        "--profile", profile, "--target", args[1],    "--target-dir",
        target_dir,  "--",    "-C",       args[3],
    };
    var child = std.process.spawn(init.io, .{
        .argv = if (args[3].len > 0) &cargo else cargo[0 .. cargo.len - 3],
        .stdin = .ignore,
    }) catch |err| {
        if (err == error.FileNotFound) std.debug.print("error: cargo not found; install Rust with rustup (see native/ratex/rust-toolchain.toml)\n", .{});
        return err;
    };
    if (!(try child.wait(init.io)).success()) return error.CargoFailed;
    const built = try std.fs.path.join(a, &.{ target_dir, args[1], if (std.mem.eql(u8, profile, "dev")) "debug" else profile });
    const cwd = std.Io.Dir.cwd();
    var i: usize = 5;
    while (i < args.len) : (i += 2) {
        try cwd.copyFile(try std.fs.path.join(a, &.{ built, args[i] }), cwd, args[i + 1], init.io, .{ .replace = true });
    }
}
