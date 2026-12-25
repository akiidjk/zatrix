//! Turns decoded pictures into BGRA: colours, size and orientation in one go.
const std = @import("std");
const Text = []const u8;

pub const Matrix = enum { bt601, bt709 };
pub const Colors = struct { matrix: Matrix = .bt709, full_range: bool = false };

/// How to turn the stored picture clockwise, after it was mirrored left to right.
pub const Orientation = struct {
    quarters: u2 = 0,
    mirrored: bool = false,

    pub fn swapsSides(self: Orientation) bool {
        return self.quarters % 2 == 1;
    }
};

/// 8 bits, with a pair of chroma samples for each four pixels.
pub const Picture = struct {
    planes: [3]Text,
    strides: [3]usize,
    width: usize,
    height: usize,

    /// As GStreamer lays them out without a word about it. Null if `bytes` is too short.
    pub fn of(bytes: Text, width: usize, height: usize) ?Picture {
        const forward = std.mem.alignForward;
        const chroma_height = (height + 1) / 2;
        const strides = [3]usize{ forward(usize, width, 4), forward(usize, (width + 1) / 2, 4), forward(usize, (width + 1) / 2, 4) };
        const first = strides[0] * forward(usize, height, 2);
        const second = first + strides[1] * chroma_height;
        if (bytes.len < second + strides[2] * chroma_height) return null;
        return .{ .planes = .{ bytes[0..first], bytes[first..second], bytes[second..][0 .. strides[2] * chroma_height] }, .strides = strides, .width = width, .height = height };
    }

    fn row(self: *const Picture, plane: usize, y: usize) Text {
        return self.planes[plane][y * self.strides[plane] ..][0..if (plane == 0) self.width else (self.width + 1) / 2];
    }
};

pub const max_side = 8192;

/// Keeps its memory from picture to picture.
pub const Converter = struct {
    gpa: std.mem.Allocator,
    halves: std.ArrayList(u8) = .empty,
    scaled: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Converter) void {
        for ([_]*std.ArrayList(u8){ &self.halves, &self.scaled, &self.lines }) |list| {
            std.crypto.secureZero(u8, list.allocatedSlice());
            list.deinit(self.gpa);
        }
    }

    /// `out` has `width * height` pixels, already turned. No side is longer than `max_side`.
    pub fn convert(self: *Converter, from: Picture, colors: Colors, orientation: Orientation, width: usize, height: usize, out: []u8) error{OutOfMemory}!void {
        const w = if (orientation.swapsSides()) height else width;
        const h = if (orientation.swapsSides()) width else height;
        const picture = try self.scale(from, w, h);
        const factors: Factors = .of(colors);
        if (orientation.quarters == 0 and !orientation.mirrored) {
            for (0..h) |y| factors.convertRow(picture.row(0, y), picture.row(1, y / 2), picture.row(2, y / 2), out[y * w * 4 ..][0 .. w * 4]);
            return;
        }
        // Some rows at a time, so that a column of them is short enough for the cache.
        const batch = 16;
        const lines = try resized(&self.lines, self.gpa, batch * w * 4);
        var first: usize = 0;
        while (first < h) : (first += batch) {
            const count = @min(batch, h - first);
            for (0..count) |i| factors.convertRow(picture.row(0, first + i), picture.row(1, (first + i) / 2), picture.row(2, (first + i) / 2), lines[i * w * 4 ..][0 .. w * 4]);
            const pixels: []align(1) const u32 = @ptrCast(lines[0 .. count * w * 4]);
            const turned: []align(1) u32 = @ptrCast(out);
            // Where the first pixel of the batch goes, and how far the next one along and down is.
            const W: isize = @intCast(width);
            const y: isize = @intCast(first);
            const last_x: isize = @intCast(w - 1);
            const last_y: isize = @intCast(h - 1);
            var at: isize, var along: isize, const down: isize = switch (orientation.quarters) {
                0 => .{ y * W, 1, W },
                1 => .{ last_y - y, W, -1 },
                2 => .{ (last_y - y) * W + last_x, -1, -W },
                3 => .{ last_x * W + y, -W, 1 },
            };
            if (orientation.mirrored) {
                at += along * last_x;
                along = -along;
            }
            // The corners of the batch are inside, so all of it is.
            for ([_]isize{ 0, last_x }) |x| for ([_]isize{ 0, @intCast(count - 1) }) |i| {
                std.debug.assert(at + along * x + down * i >= 0 and at + along * x + down * i < turned.len);
            };
            for (0..w) |x| {
                var to: usize = @bitCast(at +% along *% @as(isize, @bitCast(x)));
                var from_at = x;
                for (0..count) |_| {
                    turned.ptr[to] = pixels.ptr[from_at];
                    to +%= @bitCast(down);
                    from_at +%= w;
                }
            }
        }
    }

    fn scale(self: *Converter, from: Picture, width: usize, height: usize) !Picture {
        if (from.width == width and from.height == height) return from;
        var now = from;
        // Bilinear scaling alone would skip pixels.
        if (now.width >= width * 2 and now.height >= height * 2) {
            const half = layout(now.width / 2, now.height / 2);
            const memory = try resized(&self.halves, self.gpa, half.size);
            while (now.width >= width * 2 and now.height >= height * 2) {
                const next = layout(now.width / 2, now.height / 2);
                for (0..3) |plane| halve(now, plane, next, memory);
                now = next.over(memory);
            }
        }
        const last = layout(width, height);
        const memory = try resized(&self.scaled, self.gpa, last.size);
        for (0..3) |plane| {
            const sw = if (plane == 0) now.width else (now.width + 1) / 2;
            const sh = if (plane == 0) now.height else (now.height + 1) / 2;
            scalePlane(now.planes[plane], now.strides[plane], sw, sh, memory[last.offsets[plane]..], last.strides[plane], if (plane == 0) width else (width + 1) / 2, if (plane == 0) height else (height + 1) / 2);
        }
        return last.over(memory);
    }
};

/// A list that only holds what the next picture writes over.
fn resized(list: *std.ArrayList(u8), gpa: std.mem.Allocator, size: usize) ![]u8 {
    list.clearRetainingCapacity();
    return list.addManyAsSlice(gpa, size);
}

const Layout = struct {
    offsets: [3]usize,
    strides: [3]usize,
    width: usize,
    height: usize,
    size: usize,

    fn over(self: Layout, memory: Text) Picture {
        return .{ .planes = .{ memory[0..self.offsets[1]], memory[self.offsets[1]..self.offsets[2]], memory[self.offsets[2]..self.size] }, .strides = self.strides, .width = self.width, .height = self.height };
    }
};

fn layout(width: usize, height: usize) Layout {
    const cw = (width + 1) / 2;
    const chroma = cw * ((height + 1) / 2);
    return .{ .offsets = .{ 0, width * height, width * height + chroma }, .strides = .{ width, cw, cw }, .width = width, .height = height, .size = width * height + chroma * 2 };
}

/// `out` may be the memory of `from`, as a plane never gets ahead of what it still has to read.
fn halve(from: Picture, plane: usize, to: Layout, out: []u8) void {
    const w = if (plane == 0) to.width else (to.width + 1) / 2;
    const h = if (plane == 0) to.height else (to.height + 1) / 2;
    const sw = if (plane == 0) from.width else (from.width + 1) / 2;
    const sh = if (plane == 0) from.height else (from.height + 1) / 2;
    const stride = from.strides[plane];
    for (0..h) |y| {
        const a = from.planes[plane].ptr + @min(y * 2, sh - 1) * stride;
        const b = from.planes[plane].ptr + @min(y * 2 + 1, sh - 1) * stride;
        const line = out.ptr + to.offsets[plane] + y * to.strides[plane];
        var x: usize = 0;
        const U = @Vector(16, u16);
        while (x * 2 + 32 <= sw and x + 16 <= w) : (x += 16) {
            const p = @as(*align(1) const @Vector(16, u16), @ptrCast(a + x * 2)).*;
            const q = @as(*align(1) const @Vector(16, u16), @ptrCast(b + x * 2)).*;
            const low: U = @splat(255);
            const eight: U = @splat(8);
            const sum = (p & low) +% (p >> eight) +% (q & low) +% (q >> eight) +% @as(U, @splat(2));
            @as(*align(1) @Vector(16, u8), @ptrCast(line + x)).* = @truncate(sum >> @splat(2));
        }
        while (x < w) : (x += 1) {
            const l = @min(x * 2, sw - 1);
            const r = @min(x * 2 + 1, sw - 1);
            line[x] = @intCast((@as(u16, a[l]) + a[r] + b[l] + b[r] + 2) / 4);
        }
    }
}

/// Bilinear: first between two rows, then along the row.
fn scalePlane(src: Text, stride: usize, sw: usize, sh: usize, out: []u8, out_stride: usize, w: usize, h: usize) void {
    var line: [max_side + 1]u8 = undefined;
    const step_x: u32 = @intCast((sw << 16) / w);
    const step_y = (sh << 16) / h;
    // The middle of a pixel stays the middle, but where the picture grows.
    const first_x = (step_x -| 65536) / 2;
    const first_y = (step_y -| 65536) / 2;
    for (0..h) |j| {
        const y = first_y + j * step_y;
        const weight: u16 = @intCast(y >> 8 & 255);
        const a = src[(y >> 16) * stride ..][0..sw];
        const b = src[@min((y >> 16) + 1, sh - 1) * stride ..][0..sw];
        const U = @Vector(16, u16);
        var i: usize = 0;
        while (i + 16 <= sw) : (i += 16) {
            const mixed = @as(U, load(a[i..][0..16])) *% @as(U, @splat(256 - weight)) +% @as(U, load(b[i..][0..16])) *% @as(U, @splat(weight));
            @as(*align(1) Bytes, @ptrCast(line[i..][0..16])).* = @truncate(mixed >> @splat(8));
        }
        while (i < sw) : (i += 1) line[i] = @truncate((@as(u16, a[i]) * (256 - weight) + @as(u16, b[i]) * weight) >> 8);
        line[sw] = line[sw - 1];
        // One check for the whole row.
        std.debug.assert((first_x + (w - 1) * step_x >> 16) + 1 <= sw);
        const from: [*]const u8 = &line;
        var x = first_x;
        for (out[j * out_stride ..][0..w]) |*pixel| {
            const p = from + (x >> 16);
            const part = x >> 8 & 255;
            pixel.* = @truncate((p[0] *% (256 -% part) +% p[1] *% part) >> 8);
            x +%= step_x;
        }
    }
}

// No sum or product below leaves its 16 or 32 bits, whatever the samples are. Checking each one in
// ReleaseSafe would triple the time of a picture.
const Bytes = @Vector(16, u8);
const Words = @Vector(16, i16);

fn load(p: *const [16]u8) Bytes {
    return @as(*align(1) const Bytes, @ptrCast(p)).*;
}

const Factors = struct {
    black: i16,
    y: i16,
    red_v: i16,
    green_u: i16,
    green_v: i16,
    blue_u: i16,

    /// A product with a sample times 128 has 4 bits of fraction in its upper half.
    const one = 8192;

    fn of(colors: Colors) Factors {
        return switch (colors.full_range) {
            inline else => |full| switch (colors.matrix) {
                inline else => |matrix| comptime known: {
                    const kr = if (matrix == .bt709) 0.2126 else 0.299;
                    const kb = if (matrix == .bt709) 0.0722 else 0.114;
                    const kg = 1 - kr - kb;
                    const luma = if (full) 1.0 else 255.0 / 219.0;
                    const chroma = if (full) 1.0 else 255.0 / 224.0;
                    break :known .{
                        .black = if (full) 0 else 16,
                        .y = @round(luma * one),
                        .red_v = @round(2 * (1 - kr) * chroma * one),
                        .green_u = @round(2 * (1 - kb) * kb / kg * chroma * one),
                        .green_v = @round(2 * (1 - kr) * kr / kg * chroma * one),
                        .blue_u = @round(2 * (1 - kb) * chroma * one),
                    };
                },
            },
        };
    }

    fn convertRow(self: Factors, y: Text, u: Text, v: Text, out: []u8) void {
        // One check for the whole row.
        std.debug.assert(u.len >= (y.len + 1) / 2 and v.len >= (y.len + 1) / 2 and out.len == y.len * 4);
        var x: usize = 0;
        while (x + 16 <= y.len) : (x += 16) {
            const pixels = self.sixteen(y.ptr[x..][0..16], u.ptr[x / 2 ..][0..8], v.ptr[x / 2 ..][0..8]);
            @as(*align(1) @Vector(64, u8), @ptrCast(out.ptr[x * 4 ..][0..64])).* = pixels;
        }
        if (x == y.len) return;
        const rest = y.len - x;
        var ends: [32]u8 = @splat(0);
        @memcpy(ends[0..rest], y[x..]);
        @memcpy(ends[16..][0 .. (rest + 1) / 2], u[x / 2 ..][0 .. (rest + 1) / 2]);
        @memcpy(ends[24..][0 .. (rest + 1) / 2], v[x / 2 ..][0 .. (rest + 1) / 2]);
        const pixels: [64]u8 = self.sixteen(ends[0..16], ends[16..24], ends[24..32]);
        @memcpy(out[x * 4 ..], pixels[0 .. rest * 4]);
    }

    inline fn sixteen(self: Factors, y: *const [16]u8, u: *const [8]u8, v: *const [8]u8) @Vector(64, u8) {
        const luma = times((@as(Words, load(y)) -% @as(Words, @splat(self.black))) << @splat(7), self.y);
        const uu = centered(u);
        const vv = centered(v);
        const red = byte(luma +% times(vv, self.red_v));
        const green = byte(luma -% times(uu, self.green_u) -% times(vv, self.green_v));
        const blue = byte(luma +% times(uu, self.blue_u));
        const Pairs = @Vector(16, u16);
        const blue_green: Pairs = @bitCast(std.simd.interlace(.{ blue, green }));
        const red_alpha: Pairs = @bitCast(std.simd.interlace(.{ red, @as(Bytes, @splat(255)) }));
        return @bitCast(std.simd.interlace(.{ blue_green, red_alpha }));
    }

    inline fn centered(samples: *const [8]u8) Words {
        const eight: @Vector(8, u8) = @as(*align(1) const @Vector(8, u8), @ptrCast(samples)).*;
        const twice = [16]i32{ 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7 };
        return (@as(Words, @shuffle(u8, eight, undefined, twice)) -% @as(Words, @splat(128))) << @splat(7);
    }

    inline fn times(a: Words, factor: i16) Words {
        const Wide = @Vector(16, i32);
        // Both widened from 16 bits, or the compiler does not see that one instruction does this.
        return @truncate((@as(Wide, a) *% @as(Wide, @as(Words, @splat(factor)))) >> @splat(16));
    }

    inline fn byte(value: Words) Bytes {
        const rounded = (value +% @as(Words, @splat(8))) >> @splat(4);
        return @truncate(@as(@Vector(16, u16), @bitCast(@as(Words, @min(@max(rounded, @as(Words, @splat(0))), @as(Words, @splat(255)))))));
    }
};

const testing = std.testing;

fn convertAll(from: Picture, colors: Colors, orientation: Orientation, w: usize, h: usize) ![]u8 {
    var converter: Converter = .{ .gpa = testing.allocator };
    defer converter.deinit();
    const out = try testing.allocator.alloc(u8, w * h * 4);
    errdefer testing.allocator.free(out);
    try converter.convert(from, colors, orientation, w, h, out);
    return out;
}

test "every colour is what its matrix and range say" {
    var random: std.Random.DefaultPrng = .init(1);
    var planes: [47 * 2 + 24 * 2]u8 = undefined;
    for ([_]Matrix{ .bt601, .bt709 }, [_][2]f32{ .{ 0.299, 0.114 }, .{ 0.2126, 0.0722 } }) |matrix, k| for ([_]bool{ false, true }) |full| for (0..200) |_| {
        random.random().bytes(&planes);
        const picture: Picture = .{ .planes = .{ planes[0..94], planes[94..118], planes[118..] }, .strides = .{ 47, 24, 24 }, .width = 47, .height = 2 };
        const out = try convertAll(picture, .{ .matrix = matrix, .full_range = full }, .{}, 47, 2);
        defer testing.allocator.free(out);
        for (0..94) |i| {
            const x = i % 47;
            const y = (@as(f32, planes[i]) - @as(f32, if (full) 0 else 16)) / @as(f32, if (full) 255 else 219);
            const u = (@as(f32, planes[94 + x / 2]) - 128) / @as(f32, if (full) 255 else 224);
            const v = (@as(f32, planes[118 + x / 2]) - 128) / @as(f32, if (full) 255 else 224);
            const red = y + 2 * (1 - k[0]) * v;
            const blue = y + 2 * (1 - k[1]) * u;
            const green = (y - k[0] * red - k[1] * blue) / (1 - k[0] - k[1]);
            for ([_]f32{ blue, green, red, 1 }, out[i * 4 ..][0..4]) |expected, got| {
                try testing.expectApproxEqAbs(std.math.clamp(expected, 0, 1) * 255, @as(f32, @floatFromInt(got)), 1.1);
            }
        }
    };
}

test "a picture turns and keeps its pixels" {
    // 34 x 18, each pixel with its own grey.
    const w = 34;
    const h = 18;
    var planes: [w * h * 3 / 2]u8 = @splat(128);
    for (0..w * h) |i| planes[i] = @intCast(i * 5 % 251);
    const picture: Picture = .{ .planes = .{ planes[0 .. w * h], planes[w * h ..][0 .. w * h / 4], planes[w * h * 5 / 4 ..] }, .strides = .{ w, w / 2, w / 2 }, .width = w, .height = h };
    for (0..8) |index| {
        const orientation: Orientation = .{ .quarters = @intCast(index % 4), .mirrored = index >= 4 };
        const out_w: usize = if (orientation.swapsSides()) h else w;
        const out = try convertAll(picture, .{ .full_range = true }, orientation, out_w, w * h / out_w);
        defer testing.allocator.free(out);
        for (0..h) |y| for (0..w) |stored_x| {
            const x = if (orientation.mirrored) w - 1 - stored_x else stored_x;
            const at = switch (orientation.quarters) {
                0 => y * w + x,
                1 => x * h + h - 1 - y,
                2 => (h - 1 - y) * w + w - 1 - x,
                3 => (w - 1 - x) * h + y,
            };
            try testing.expectEqual(planes[y * w + stored_x], out[at * 4]);
        };
    }
}

test "a picture of any size keeps its halves in place" {
    var random: std.Random.DefaultPrng = .init(2);
    const r = random.random();
    for (0..300) |_| {
        const w = r.intRangeAtMost(usize, 1, 90);
        const h = r.intRangeAtMost(usize, 1, 90);
        const size = layout(w, h);
        const memory = try testing.allocator.alloc(u8, size.size);
        defer testing.allocator.free(memory);
        @memset(memory, 128);
        for (0..w * h) |i| memory[i] = if (i % w >= w / 2) 235 else 16;
        const out_w = r.intRangeAtMost(usize, 1, 120);
        const out_h = r.intRangeAtMost(usize, 1, 120);
        errdefer std.debug.print("{d}x{d} to {d}x{d}\n", .{ w, h, out_w, out_h });
        const out = try convertAll(size.over(memory), .{}, .{}, out_w, out_h);
        defer testing.allocator.free(out);
        if (w < 16 or out_w < 16) continue;
        for (0..out_h) |y| {
            try testing.expect(out[(y * out_w + out_w / 4) * 4] < 2);
            try testing.expect(out[(y * out_w + out_w * 3 / 4) * 4] > 253);
        }
    }
}

test "fine lines become grey when the picture shrinks" {
    const w = 256;
    const size = layout(w, w);
    const memory = try testing.allocator.alloc(u8, size.size);
    defer testing.allocator.free(memory);
    @memset(memory, 128);
    for (0..w * w) |i| memory[i] = if (i % 2 == 0) 0 else 254;
    const out = try convertAll(size.over(memory), .{ .full_range = true }, .{}, 60, 60);
    defer testing.allocator.free(out);
    for (0..60 * 60) |i| try testing.expectApproxEqAbs(127, @as(f32, @floatFromInt(out[i * 4])), 2);
}

test "planes that are too short are no picture" {
    var bytes: [64 * 48 + 32 * 24 * 2]u8 = undefined;
    try testing.expect(Picture.of(&bytes, 64, 48) != null);
    try testing.expect(Picture.of(bytes[1..], 64, 48) == null);
    // Odd sides have padding.
    const odd = Picture.of(&bytes, 63, 47).?;
    try testing.expectEqual([3]usize{ 64, 32, 32 }, odd.strides);
    try testing.expectEqual(64 * 48, odd.planes[0].len);
}
