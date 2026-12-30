//! The colors of a theme that the user made, and its text form: `Name #0B100E #…`, with one color
//! for each `Part`. That form is what is saved, and what people send each other.
const std = @import("std");
const i18n = @import("i18n.zig");
const Color = @import("nanoui").ui.Color;
const Text = []const u8;
const Palette = @This();

pub const Part = enum {
    background,
    sidebar,
    card,
    accent,
    text,
    muted,
    border,

    pub fn label(self: Part) Text {
        return switch (self) {
            .background => i18n.mark("Background"),
            .sidebar => i18n.mark("Sidebar and panels"),
            .card => i18n.mark("Cards and inputs"),
            .accent => i18n.mark("Accent"),
            .text => i18n.mark("Text"),
            .muted => i18n.mark("Muted text"),
            .border => i18n.mark("Borders"),
        };
    }
};

const count = std.enums.values(Part).len;

colors: [count]u24,

pub fn get(self: Palette, part: Part) Color {
    return .hex(self.colors[@backingInt(part)]);
}

pub fn toHex(color: Color) u24 {
    var value: u24 = 0;
    for ([_]f32{ color.r, color.g, color.b }) |part| value = value << 8 | @as(u24, @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255)));
    return value;
}

/// With or without the `#`.
pub fn parseColor(typed: Text) ?u24 {
    const text = std.mem.trim(u8, typed, " \t\r\n");
    const digits = text[if (text.len > 0 and text[0] == '#') 1 else 0..];
    if (digits.len != 6) return null;
    for (digits) |char| if (!std.ascii.isHex(char)) return null;
    return std.fmt.parseInt(u24, digits, 16) catch null;
}

/// As WCAG 2 counts it, from 1 to 21.
pub fn contrast(a: Color, b: Color) f32 {
    const x = luminance(a);
    const y = luminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

pub fn luminance(color: Color) f32 {
    var linear: [3]f32 = undefined;
    for (&linear, [_]f32{ color.r, color.g, color.b }) |*out, v| out.* = if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
}

/// What reads best on `color`.
pub fn inkOn(color: Color) Color {
    const dark: Color = .hex(0x101010);
    return if (contrast(color, dark) >= contrast(color, .white)) dark else .white;
}

pub fn isReadable(self: Palette) bool {
    for ([_]Part{ .background, .sidebar, .card }) |under| {
        if (contrast(self.get(.text), self.get(under)) < 4.5 or contrast(self.get(.muted), self.get(under)) < 3) return false;
    }
    return true;
}

/// Whether buttons, checks and the focus can be told from what is under them. The ready-made accents
/// go down to 2.4 on light themes. The text on a button follows `inkOn`.
pub fn showsAccent(self: Palette) bool {
    for ([_]Part{ .background, .sidebar, .card }) |under| if (contrast(self.get(.accent), self.get(under)) < 2) return false;
    return true;
}

pub fn write(self: Palette, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (self.colors, 0..) |color, i| try out.print("{s}#{X:0>6}", .{ if (i > 0) " " else "", color });
}

pub fn jsonStringify(self: Palette, json: anytype) !void {
    var buffer: [count * 8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    self.write(&out) catch unreachable;
    try json.write(out.buffered());
}

pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) std.json.ParseFromValueError!Palette {
    if (value != .string) return error.UnexpectedToken;
    const named = Named.split(value.string) orelse return error.InvalidCharacter;
    return named.palette;
}

/// A theme with a name.
pub const Named = struct {
    pub const max_name = 40;

    name: [max_name]u8 = @splat(0),
    len: u8 = 0,
    palette: Palette = .{ .colors = @splat(0) },

    pub fn title(self: *const Named) Text {
        return self.name[0..self.len];
    }

    pub fn init(name: Text, palette: Palette) ?Named {
        const text = std.mem.trim(u8, name, " \t\r\n");
        if (text.len == 0 or text.len > max_name or !std.unicode.utf8ValidateSlice(text)) return null;
        // Control characters, and what would read as a color.
        for (text) |char| if (char < 0x20 or char == 0x7f or char == '#') return null;
        var self: Named = .{ .len = @intCast(text.len), .palette = palette };
        @memcpy(self.name[0..text.len], text);
        return self;
    }

    /// From a text that somebody sent, so from anywhere.
    pub fn parse(text: Text) ?Named {
        const parts = split(text) orelse return null;
        return init(parts.name, parts.palette);
    }

    pub fn format(self: Named, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.print("{s} ", .{self.title()});
        try self.palette.write(out);
    }

    fn split(text: Text) ?struct { name: Text, palette: Palette } {
        const start = std.mem.findScalar(u8, text, '#') orelse return null;
        var palette: Palette = undefined;
        var colors = std.mem.tokenizeAny(u8, text[start..], " \t\r\n");
        for (&palette.colors) |*color| {
            const token = colors.next() orelse return null;
            if (token[0] != '#') return null;
            color.* = parseColor(token) orelse return null;
        }
        return if (colors.next() == null) .{ .name = text[0..start], .palette = palette } else null;
    }
};

/// The saved ones, in a fixed place, so that they compare and copy like the other choices.
pub const Saved = struct {
    pub const max = 24;

    items: [max]Named = @splat(.{}),
    len: usize = 0,

    pub fn slice(self: *const Saved) []const Named {
        return self.items[0..self.len];
    }

    /// Replaces the one with that name. False if there is no room.
    pub fn put(self: *Saved, theme: Named) bool {
        for (self.items[0..self.len]) |*item| if (std.mem.eql(u8, item.title(), theme.title())) {
            item.* = theme;
            return true;
        };
        if (self.len == max) return false;
        self.items[self.len] = theme;
        self.len += 1;
        return true;
    }

    pub fn remove(self: *Saved, index: usize) void {
        std.mem.copyForwards(Named, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
        self.len -= 1;
        self.items[self.len] = .{};
    }

    pub fn jsonStringify(self: Saved, json: anytype) !void {
        try json.beginArray();
        for (self.slice()) |theme| {
            var buffer: [Named.max_name + count * 8 + 1]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            theme.format(&out) catch unreachable;
            try json.write(out.buffered());
        }
        try json.endArray();
    }

    /// Skips what it does not understand.
    pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) std.json.ParseFromValueError!Saved {
        if (value != .array) return error.UnexpectedToken;
        var self: Saved = .{};
        for (value.array.items) |item| if (item == .string) if (Named.parse(item.string)) |theme| {
            _ = self.put(theme);
        };
        return self;
    }
};

test "a theme survives being sent as text, and nothing else is taken for one" {
    const palette: Palette = .{ .colors = .{ 0x0b100e, 0x101815, 0x17211d, 0x2e9e6b, 0xf2f3f5, 0x9ca1aa, 0x00000a } };
    const theme = Named.init("  Midnight Emerald ", palette).?;
    var buffer: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{theme});
    try std.testing.expectEqualStrings("Midnight Emerald #0B100E #101815 #17211D #2E9E6B #F2F3F5 #9CA1AA #00000A", text);
    try std.testing.expectEqualDeep(theme, Named.parse(text).?);
    for ([_]Text{
        "",
        "Name",
        "Name #0B100E",
        "#0B100E #101815 #17211D #2E9E6B #F2F3F5 #9CA1AA #00000A",
        "N #0B100E #101815 #17211D #2E9E6B #F2F3F5 #9CA1AA #00000A #000000",
        "N #0B100E #101815 #17211D #2E9E6B #F2F3F5 #9CA1AA #0000_A",
        "N\x1b[ #0B100E #101815 #17211D #2E9E6B #F2F3F5 #9CA1AA #00000A",
        "N\xff #0B100E #101815 #17211D #2E9E6B #F2F3F5 #9CA1AA #00000A",
    }) |bad| try std.testing.expectEqual(null, Named.parse(bad));
    try std.testing.expect(palette.isReadable());
    try std.testing.expectApproxEqAbs(21, contrast(.white, .black), 0.01);

    var saved: Saved = .{};
    try std.testing.expect(saved.put(theme) and saved.put(theme) and saved.len == 1);
    for (1..Saved.max) |i| try std.testing.expect(saved.put(Named.init(try std.fmt.bufPrint(&buffer, "{d}", .{i}), palette).?));
    try std.testing.expect(!saved.put(Named.init("one more", palette).?));
    saved.remove(0);
    try std.testing.expect(saved.len == Saved.max - 1 and std.mem.eql(u8, saved.slice()[0].title(), "1"));
}
