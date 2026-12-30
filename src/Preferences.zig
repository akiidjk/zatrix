//! Keeps what the user chose in the settings for the next start, in `zatrix/settings.json` of the
//! data directory. It holds no account data, except the names of sections that the user made here.
const std = @import("std");
const design = @import("design.zig");
const Settings = @import("ui/Settings.zig");
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Preferences = @This();

pub const Choices = struct {
    /// Index of `design.presets`.
    theme: usize = 0,
    look: design.ThemeCustomization = .{},
    app: Settings.Choices = .{},

    /// The file can be damaged or edited by hand.
    fn valid(self: Choices) Choices {
        var next = self;
        if (next.theme >= design.presets.len) next.theme = 0;
        if (next.look.accent_swatch >= design.accent_swatches.len) next.look.accent_swatch = 0;
        const scale = next.look.font_scale;
        next.look.font_scale = if (std.math.isFinite(scale)) std.math.clamp(scale, 0.85, 1.25) else 1;
        next.app.notification_mode = @min(next.app.notification_mode, 2);
        next.app.sections = next.app.sections.valid();
        next.app.sidebars = next.app.sidebars.valid();
        return next;
    }
};

/// Off in tests and previews, which must not touch the choices of the user.
enabled: bool = false,
/// The file is there but cannot be read, so it is left alone.
unreadable: bool = false,
/// The last change did not reach the disk.
unsaved: bool = false,
stored: Choices = .{},
pending: Choices = .{},

/// The choices of the last time, and the defaults for what is missing or unknown in the file.
pub fn load(self: *Preferences, io: std.Io, root: Text) Choices {
    self.enabled = true;
    self.unreadable = false;
    self.stored = read(io, root) catch |err| blk: {
        self.unreadable = switch (err) {
            error.FileNotFound, error.NoDataDir => false,
            else => true,
        };
        break :blk .{};
    };
    self.pending = self.stored;
    return self.stored;
}

fn read(io: std.Io, root: Text) !Choices {
    const path = try filePath(root);
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024));
    defer gpa.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var choices: Choices = .{};
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => .null,
    };
    if (value == .object) {
        merge(Choices, arena.allocator(), &choices, value);
    } else {
        // Kept for whoever wrote it, as the next change replaces the file.
        const kept = try std.mem.concat(gpa, u8, &.{ path, ".bad" });
        defer gpa.free(kept);
        try std.Io.Dir.cwd().rename(path, std.Io.Dir.cwd(), kept, io);
    }
    return choices.valid();
}

/// Takes over each value that is understood. One of another version must not cost the others.
fn merge(comptime T: type, a: std.mem.Allocator, to: *T, value: std.json.Value) void {
    if (@typeInfo(T) != .@"struct" or @hasDecl(T, "jsonParseFromValue")) {
        to.* = std.json.parseFromValueLeaky(T, a, value, .{}) catch return;
    } else if (value == .object) {
        inline for (comptime std.meta.fieldNames(T)) |name| {
            if (value.object.get(name)) |field| merge(@FieldType(T, name), a, &@field(to, name), field);
        }
    }
}

pub const Step = enum { unchanged, waiting, saved, failed };

/// Saves changed choices once they have rested for a frame, so a slider writes only where it stops.
pub fn step(self: *Preferences, io: std.Io, root: Text, now: Choices) Step {
    if (!self.enabled or std.meta.eql(now, self.stored)) return .unchanged;
    if (!std.meta.eql(now, self.pending)) {
        self.pending = now;
        return .waiting;
    }
    // Also after a failure, which would only repeat itself on every frame.
    self.stored = now;
    self.unsaved = true;
    if (self.unreadable) return .failed;
    write(io, root, now) catch return .failed;
    self.unsaved = false;
    return .saved;
}

/// Tries once more to save what failed.
pub fn retry(self: *Preferences, io: std.Io, root: Text) void {
    if (self.enabled and self.unsaved and !self.unreadable) write(io, root, self.stored) catch return;
    self.unsaved = false;
}

fn write(io: std.Io, root: Text, now: Choices) !void {
    const path = try filePath(root);
    defer gpa.free(path);
    const bytes = try std.json.Stringify.valueAlloc(gpa, now, .{ .whitespace = .indent_2 });
    defer gpa.free(bytes);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn filePath(root: Text) ![]u8 {
    if (!std.fs.path.isAbsolute(root)) return error.NoDataDir;
    return std.fs.path.join(gpa, &.{ root, "zatrix", "settings.json" });
}

test "choices last until the next start, and nothing understood or unreadable in the file is lost" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var first: Preferences = .{};
    try std.testing.expectEqual(.unchanged, first.step(io, root, .{ .theme = 1 }));
    try std.testing.expectEqualDeep(Choices{}, first.load(io, root));
    var now: Choices = .{ .theme = 2 };
    now.look.chat.clock.hours = .h12;
    now.look.font_scale = 1.1;
    now.app.show_typing = false;
    now.app.compact_sidebar = true;
    now.app.list_filters = false;
    now.app.sidebars = .{ .list = 333, .panel = 444, .is_list_hidden = true };
    try std.testing.expect(now.app.sections.create("u.Work"));
    now.app.sections.order = .{ .rooms, .custom, .favourites, .direct };
    now.app.sections.toggle(.{ .kind = .custom, .tag = "u.work" });
    now.look.palette = design.presets[2].palette();
    _ = now.app.themes.put(design.Palette.Named.init("Notte è \"blu\"", now.look.palette.?).?);
    try std.testing.expectEqual(.waiting, first.step(io, root, now));
    try std.testing.expectEqual(.saved, first.step(io, root, now));
    try std.testing.expectEqual(.unchanged, first.step(io, root, now));
    var second: Preferences = .{};
    try std.testing.expectEqualDeep(now, second.load(io, root));

    // Of an older or newer version, or edited by hand.
    try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/settings.json", .data = "{\"theme\":99,\"new\":1,\"look\":{\"font_scale\":40,\"accent_swatch\":77},\"app\":{\"notification_mode\":9,\"sidebars\":{\"list\":1,\"panel\":60000}}}" });
    const fixed = second.load(io, root);
    try std.testing.expect(fixed.theme == 0 and fixed.look.accent_swatch == 0 and fixed.look.font_scale == 1.25 and fixed.app.notification_mode == 2);
    try std.testing.expect(fixed.app.sidebars.list == 200 and fixed.app.sidebars.panel == 640);
    for ([_]Text{ "{\"theme\":-1}", "{\"look\":{\"density\":\"odd\",\"chat\":[]},\"app\":null}", "", "{", "[]" }) |damaged| {
        try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/settings.json", .data = damaged });
        try std.testing.expectEqualDeep(Choices{}, second.load(io, root));
    }
    const kept = try tmp.dir.readFileAlloc(io, "zatrix/settings.json.bad", gpa, .limited(64));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("[]", kept);
    try std.testing.expect(!second.unreadable);
    // One value of another version does not cost the others.
    try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/settings.json", .data = "{\"theme\":1,\"look\":{\"density\":\"odd\",\"chat\":{\"markdown\":false}},\"app\":{\"send_read_receipts\":false}}" });
    const partly = second.load(io, root);
    try std.testing.expect(partly.theme == 1 and partly.look.density == .default and !partly.look.chat.markdown and !partly.app.send_read_receipts);

    // So does one theme.
    try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/settings.json", .data = "{\"look\":{\"palette\":\"red\"},\"app\":{\"themes\":[7,\"Odd #1\",\"Good #000000 #000000 #000000 #000000 #FFFFFF #FFFFFF #000000\"],\"show_typing\":false}}" });
    const themed = second.load(io, root);
    try std.testing.expect(themed.look.palette == null and !themed.app.show_typing);
    try std.testing.expectEqualStrings("Good", themed.app.themes.slice()[0].title());
    try std.testing.expectEqual(1, themed.app.themes.len);

    // What failed is tried once more at the end.
    _ = second.step(io, "relative", now);
    try std.testing.expectEqual(.failed, second.step(io, "relative", now));
    second.retry(io, root);
    try std.testing.expectEqualDeep(now, second.load(io, root));

    // A file that cannot be read is not replaced.
    try tmp.dir.deleteFile(io, "zatrix/settings.json");
    try tmp.dir.createDir(io, "zatrix/settings.json", .default_dir);
    try std.testing.expectEqualDeep(Choices{}, second.load(io, root));
    _ = second.step(io, root, now);
    try std.testing.expect(second.unreadable and second.step(io, root, now) == .failed);
}
