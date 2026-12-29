//! Writes the licenses of the Rust code inside our shared libraries. Fails for a crate without a text.
//! Arguments: the target of Rust, the folder with the texts for crates that ship none, where the notices
//! of the standard library go, and then for each library the folder of its crate and where its file goes.
const std = @import("std");

const Metadata = struct {
    packages: []const Package,
    resolve: struct { root: []const u8, nodes: []const Node },
};
const Package = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    license: ?[]const u8,
    repository: ?[]const u8,
    source: ?[]const u8,
    manifest_path: []const u8,
};
const Node = struct {
    id: []const u8,
    deps: []const struct { pkg: []const u8, dep_kinds: []const struct { kind: ?[]const u8 } },
};

/// From the repositories of these crates, which leave the text out of what they publish.
fn fallback(package: Package) ?[]const u8 {
    if (std.mem.startsWith(u8, package.name, "ruma")) return "ruma-MIT.txt";
    if (std.mem.startsWith(u8, package.name, "ratex-")) return "RaTeX-MIT.txt";
    if (std.mem.eql(u8, package.name, "decancer")) return "decancer-MIT.txt";
    const license = package.license orelse return null;
    // These texts name no copyright holder.
    if (std.mem.eql(u8, license, "Apache-2.0")) return "Apache-2.0.txt";
    if (std.mem.eql(u8, license, "MPL-2.0")) return "MPL-2.0.txt";
    return null;
}

fn isLicense(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, ".rs")) return false;
    for ([_][]const u8{ "licen", "copying", "copyright", "notice", "unlicense" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 6 or args.len % 2 != 0) return error.InvalidArguments;
    // Inside the folder of a crate, rustup takes the toolchain that the crate pins.
    const sysroot = std.mem.trimEnd(u8, try output(a, io, args[4], &.{ "rustc", "--print", "sysroot" }), "\r\n");
    const cwd = std.Io.Dir.cwd();
    const notices = try std.fs.path.join(a, &.{ sysroot, "share", "doc", "rust", "COPYRIGHT-library.html" });
    cwd.copyFile(notices, cwd, args[3], io, .{ .replace = true }) catch |err| {
        std.debug.print("error: no {s}; install Rust with rustup\n", .{notices});
        return err;
    };
    var i: usize = 4;
    while (i < args.len) : (i += 2) try writeCrates(a, io, args[1], args[2], args[i], args[i + 1]);
}

fn writeCrates(a: std.mem.Allocator, io: std.Io, target: []const u8, texts_dir: []const u8, crate_dir: []const u8, out_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const metadata = try std.json.parseFromSliceLeaky(Metadata, a, try output(a, io, crate_dir, &.{
        "cargo", "metadata", "--quiet", "--locked", "--format-version", "1", "--filter-platform", target,
    }), .{ .ignore_unknown_fields = true });

    var nodes: std.StringHashMapUnmanaged(Node) = .empty;
    for (metadata.resolve.nodes) |node| try nodes.put(a, node.id, node);
    // What only builds or tests the library is not part of it.
    var linked: std.StringArrayHashMapUnmanaged(void) = .empty;
    try linked.put(a, metadata.resolve.root, {});
    var next: usize = 0;
    while (next < linked.count()) : (next += 1) {
        for (nodes.get(linked.keys()[next]).?.deps) |dep| for (dep.dep_kinds) |dep_kind| {
            if (dep_kind.kind == null) try linked.put(a, dep.pkg, {});
        };
    }

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("This library contains the following Rust crates. Their sources are at https://crates.io.\n\n");
    var texts: std.StringArrayHashMapUnmanaged(std.ArrayList(u8)) = .empty;
    var is_incomplete = false;
    for (metadata.packages) |package| {
        if (package.source == null or !linked.contains(package.id)) continue;
        try w.print("{s} {s} - {s} - {s}\n", .{ package.name, package.version, package.license orelse "see below", package.repository orelse "" });
        const folder = std.fs.path.dirname(package.manifest_path).?;
        var dir = try cwd.openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(a);
        var found: std.ArrayList([]const u8) = .empty;
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file and isLicense(entry.basename)) try found.append(a, try std.fs.path.join(a, &.{ folder, entry.path }));
        }
        // The order of a folder differs between systems.
        std.mem.sort([]const u8, found.items, {}, lessThan);
        if (found.items.len == 0) {
            if (fallback(package)) |name| try found.append(a, try std.fs.path.join(a, &.{ texts_dir, name })) else {
                std.debug.print("error: {s} {s} ({s}) ships no license: add its text to native/licenses\n", .{ package.name, package.version, package.license orelse "unknown" });
                is_incomplete = true;
            }
        }
        for (found.items) |path| {
            const raw = try cwd.readFileAlloc(io, path, a, .limited(1 << 20));
            const text = std.mem.trim(u8, try std.mem.replaceOwned(u8, a, raw, "\r\n", "\n"), "\n");
            const entry = try texts.getOrPutValue(a, text, .empty);
            try entry.value_ptr.print(a, "{s}{s} {s}", .{ if (entry.value_ptr.items.len == 0) "" else ", ", package.name, package.version });
        }
    }
    if (is_incomplete) return error.MissingLicense;
    const rule: [80]u8 = @splat('=');
    for (texts.keys(), texts.values()) |text, used| try w.print("\n{s}\n{s}\n\n{s}\n", .{ rule, used.items, text });
    try cwd.writeFile(io, .{ .sub_path = out_path, .data = out.written() });
}

fn output(a: std.mem.Allocator, io: std.Io, dir: []const u8, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = dir } });
    if (result.term.success()) return result.stdout;
    std.debug.print("{s}", .{result.stderr});
    return error.CargoFailed;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
