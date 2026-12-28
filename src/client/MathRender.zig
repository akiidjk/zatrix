//! Formulas as pictures, drawn by RaTeX in `native/ratex` with `-Dmath=true`. Slow, so never on the UI
//! thread. `MathCache` calls it. Nothing here logs.
const std = @import("std");
const is_enabled = @import("build_options").math_enabled;

pub const Request = struct {
    tex: []const u8,
    /// On its own, as opposed to in a line of text.
    display: bool,
    /// In points.
    size: f32,
    /// Pixels in a point.
    scale: f32,
    /// `0xRRGGBBAA`.
    color: u32,
    max_width: u32,
};

pub const Picture = struct {
    /// Premultiplied, without gaps between rows.
    bgra: []u8,
    width: u32,
    height: u32,
    /// Pixels from the top down to the line that the text stands on.
    baseline: f32,
};

/// `Unsupported` is LaTeX that RaTeX does not know, or a sign that the KaTeX fonts lack.
pub const Error = error{ Unsupported, TooLarge, InvalidRequest, Failed, OutOfMemory };

pub const Drawer = *const fn (gpa: std.mem.Allocator, request: Request) Error!Picture;

/// Null without `-Dmath=true`.
pub const native: ?Drawer = if (is_enabled) &render else null;

const c = struct {
    const Out = extern struct { pixels: ?[*]u8 = null, len: usize = 0, width: u32 = 0, height: u32 = 0, baseline_px: f32 = 0 };
    extern fn zatrix_math_render(tex: [*]const u8, tex_len: usize, display: bool, font_size_px: f32, scale: f32, color_rgba: u32, max_width_px: u32, out: *Out) i32;
    extern fn zatrix_math_free(pixels: ?[*]u8, len: usize) void;
};

/// The pixels belong to `gpa`.
fn render(gpa: std.mem.Allocator, request: Request) Error!Picture {
    var out: c.Out = .{};
    switch (c.zatrix_math_render(request.tex.ptr, request.tex.len, request.display, request.size, request.scale, request.color, request.max_width, &out)) {
        0 => {},
        1 => return error.InvalidRequest,
        2 => return error.Unsupported,
        3 => return error.TooLarge,
        else => return error.Failed,
    }
    defer c.zatrix_math_free(out.pixels, out.len);
    return .{ .bgra = try gpa.dupe(u8, out.pixels.?[0..out.len]), .width = out.width, .height = out.height, .baseline = out.baseline_px };
}

test "the library draws formulas and refuses what it cannot draw" {
    if (!is_enabled) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var request: Request = .{ .tex = "x", .display = false, .size = 16, .scale = 2, .color = 0xff0000ff, .max_width = 2048 };
    const line = try render(gpa, request);
    defer gpa.free(line.bgra);
    try std.testing.expectEqual(line.width * line.height * 4, line.bgra.len);
    var is_drawn = false;
    var i: usize = 0;
    while (i < line.bgra.len) : (i += 4) {
        const pixel = line.bgra[i..][0..4];
        // Red, as BGRA.
        try std.testing.expect(pixel[0] == 0 and pixel[1] == 0 and pixel[2] == pixel[3]);
        is_drawn = is_drawn or pixel[3] > 200;
    }
    try std.testing.expect(is_drawn and line.baseline > 0 and line.baseline <= @as(f32, @floatFromInt(line.height)));

    for ([_][]const u8{ "\\frac{a}{b}", "\\begin{pmatrix}a&b\\\\c&d\\end{pmatrix}", "\\sqrt{\\frac{1}{x}}", "\\int_0^\\infty e^{-\\alpha x^2}\\,dx" }) |tex| {
        for ([_]bool{ false, true }) |display| {
            request.tex = tex;
            request.display = display;
            const picture = try render(gpa, request);
            defer gpa.free(picture.bgra);
            try std.testing.expect(picture.height > line.height);
        }
    }
    request.tex = "\\nosuchmacro{x}";
    try std.testing.expectError(error.Unsupported, render(gpa, request));
    request.tex = &@as([4097]u8, @splat('x'));
    try std.testing.expectError(error.TooLarge, render(gpa, request));
    request.tex = "\\rule{1000em}{1000em}";
    try std.testing.expectError(error.TooLarge, render(gpa, request));
    request.size = 0;
    try std.testing.expectError(error.InvalidRequest, render(gpa, request));
}
