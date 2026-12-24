//! Keeps what the user chose in the settings for the next start, in `zatrix/settings.json` of the
//! data directory. It holds no account data.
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
        return next;
    }
};

/// Off in tests and previews, which must not touch the choices of the user.
enabled: bool = false,
stored: Choices = .{},
pending: Choices = .{},

/// The choices of the last time. A missing or damaged file means the defaults.
pub fn load(self: *Preferences, io: std.Io, root: Text) Choices {
    self.enabled = true;
    self.stored = read(io, root) catch .{};
    self.pending = self.stored;
    return self.stored;
}

fn read(io: std.Io, root: Text) !Choices {
    const path = try filePath(root);
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024));
    defer gpa.free(bytes);
    const parsed = try std.json.parseFromSlice(Choices, gpa, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return parsed.value.valid();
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
    write(io, root, now) catch return .failed;
    return .saved;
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

test "choices last until the next start, and a damaged file means the defaults" {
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
    try std.testing.expectEqual(.waiting, first.step(io, root, now));
    try std.testing.expectEqual(.saved, first.step(io, root, now));
    try std.testing.expectEqual(.unchanged, first.step(io, root, now));
    var second: Preferences = .{};
    try std.testing.expectEqualDeep(now, second.load(io, root));

    // Of an older or newer version, or edited by hand.
    try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/settings.json", .data = "{\"theme\":99,\"new\":1,\"look\":{\"font_scale\":40,\"accent_swatch\":77},\"app\":{\"notification_mode\":9}}" });
    const fixed = second.load(io, root);
    try std.testing.expect(fixed.theme == 0 and fixed.look.accent_swatch == 0 and fixed.look.font_scale == 1.25 and fixed.app.notification_mode == 2);
    for ([_]Text{ "", "{", "[]", "{\"theme\":-1}", "{\"look\":{\"density\":\"odd\"}}" }) |damaged| {
        try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/settings.json", .data = damaged });
        try std.testing.expectEqualDeep(Choices{}, second.load(io, root));
    }
    _ = second.step(io, "relative", now);
    try std.testing.expectEqual(.failed, second.step(io, "relative", now));
}
