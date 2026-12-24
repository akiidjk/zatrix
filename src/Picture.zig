//! Turns pictures that NanoUI cannot draw itself into PNG: WebP with libwebp, and AVIF, HEIC, JPEG XL,
//! TIFF and BMP with what the system brings (gdk-pixbuf on Linux, ImageIO on macOS).
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const Text = []const u8;

/// The longest side of the result, as NanoUI draws no more.
const max_side = 1024;
/// A small file can claim a huge picture.
const max_pixels = 50_000_000;

const Kind = enum { webp, avif, heic, jxl, tiff, bmp };

/// By content, as the type that the sender gives proves nothing.
fn detect(bytes: Text) ?Kind {
    if (bytes.len < 16) return null;
    if (std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    if (std.mem.eql(u8, bytes[4..8], "ftyp")) {
        for ([_]Text{ "avif", "avis" }) |brand| if (std.mem.eql(u8, bytes[8..12], brand)) return .avif;
        for ([_]Text{ "heic", "heix", "heim", "heis", "mif1", "msf1" }) |brand| if (std.mem.eql(u8, bytes[8..12], brand)) return .heic;
        return null;
    }
    if (std.mem.startsWith(u8, bytes, "\xff\x0a") or std.mem.startsWith(u8, bytes, "\x00\x00\x00\x0cJXL ")) return .jxl;
    if (std.mem.startsWith(u8, bytes, "II*\x00") or std.mem.startsWith(u8, bytes, "MM\x00*")) return .tiff;
    if (std.mem.startsWith(u8, bytes, "BM")) return .bmp;
    return null;
}

/// Whether a picture of this MIME type has a chance to be shown here.
pub fn knows(mime: Text) bool {
    if (std.ascii.eqlIgnoreCase(mime, "image/webp")) return true;
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return false;
    return for ([_]Text{ "image/avif", "image/heic", "image/heif", "image/jxl", "image/tiff", "image/bmp" }) |known| {
        if (std.ascii.eqlIgnoreCase(mime, known)) break true;
    } else false;
}

/// The picture as PNG, scaled down to what can be drawn. Null if it is another format, damaged, or
/// the system cannot read it. Runs on any thread.
pub fn toPng(gpa: std.mem.Allocator, bytes: Text) ?[]u8 {
    const kind = detect(bytes) orelse return null;
    const picture = (if (kind == .webp)
        webp(gpa, bytes)
    else switch (builtin.os.tag) {
        .linux => Pixbuf.decode(gpa, bytes),
        .macos => native(gpa, bytes),
        else => error.Unsupported,
    }) catch return null;
    defer gpa.free(picture.bgra);
    return ui.png.encode(gpa, .{ .bytes = picture.bgra, .width = picture.width, .height = picture.height }) catch null;
}

/// Premultiplied BGRA without padding.
const Pixels = struct { bgra: []u8, width: u32, height: u32 };

fn native(gpa: std.mem.Allocator, bytes: Text) !Pixels {
    const d = try ui.decodeImage(gpa, bytes, max_side);
    return .{ .bgra = d.bgra, .width = d.w, .height = d.h };
}

extern fn WebPGetInfo(data: [*]const u8, size: usize, width: *c_int, height: *c_int) c_int;
extern fn WebPDecodeBGRAInto(data: [*]const u8, size: usize, out: [*]u8, out_size: usize, stride: c_int) ?[*]u8;

fn webp(gpa: std.mem.Allocator, file: Text) !Pixels {
    const bytes = firstFrame(file);
    var w: c_int = 0;
    var h: c_int = 0;
    if (WebPGetInfo(bytes.ptr, bytes.len, &w, &h) == 0 or w <= 0 or h <= 0) return error.Damaged;
    const width: u32 = @intCast(w);
    const height: u32 = @intCast(h);
    if (@as(u64, width) * height > max_pixels) return error.TooLarge;
    const full = try gpa.alloc(u8, @as(usize, width) * height * 4);
    defer gpa.free(full);
    if (WebPDecodeBGRAInto(bytes.ptr, bytes.len, full.ptr, full.len, w * 4) == null) return error.Damaged;
    return shrink(gpa, full, width, height, width * 4, .{ 0, 1, 2, 3 });
}

/// libwebp's plain decoder refuses animations, but takes the data of a single frame.
fn firstFrame(file: Text) Text {
    var at: usize = 12;
    while (at + 8 <= file.len) {
        const len = std.mem.readInt(u32, file[at + 4 ..][0..4], .little);
        const data = file[at + 8 ..];
        if (len > data.len) break;
        if (std.mem.eql(u8, file[at..][0..4], "ANMF")) return if (len > 16) data[16..len] else file;
        at += 8 + @as(usize, len) + (len & 1);
    }
    return file;
}

/// Averages straight pixels down to `max_side`, premultiplied. `order` says where blue, green, red
/// and alpha are. Without alpha it is null.
fn shrink(gpa: std.mem.Allocator, src: Text, w: u32, h: u32, stride: usize, order: [4]?u3) !Pixels {
    const longest = @max(w, h);
    const limit = @min(longest, max_side);
    const nw: u32 = @max(1, @as(u32, @intCast(@as(u64, w) * limit / longest)));
    const nh: u32 = @max(1, @as(u32, @intCast(@as(u64, h) * limit / longest)));
    const step: usize = if (order[3] == null) 3 else 4;
    const out = try gpa.alloc(u8, @as(usize, nw) * nh * 4);
    for (0..nh) |y| for (0..nw) |x| {
        const y0 = y * h / nh;
        const y1 = @max(y0 + 1, (y + 1) * h / nh);
        const x0 = x * w / nw;
        const x1 = @max(x0 + 1, (x + 1) * w / nw);
        var sum: [4]u64 = @splat(0);
        for (y0..y1) |sy| for (x0..x1) |sx| {
            const p = src[sy * stride + sx * step ..][0..step];
            const alpha: u64 = if (order[3]) |i| p[i] else 255;
            for (0..3) |i| sum[i] += p[order[i].?] * alpha;
            sum[3] += alpha;
        };
        const n = (y1 - y0) * (x1 - x0);
        const px = out[(y * nw + x) * 4 ..][0..4];
        for (0..3) |i| px[i] = @intCast(sum[i] / (n * 255));
        px[3] = @intCast(sum[3] / n);
    };
    return .{ .bgra = out, .width = nw, .height = nh };
}

/// Loaded when first needed, so nothing is missing at start without it.
const Pixbuf = struct {
    const Loader = opaque {};
    const Buf = opaque {};

    fn symbol(lib: *anyopaque, comptime T: type, name: [*:0]const u8) !*const T {
        return @ptrCast(@alignCast(std.c.dlsym(lib, name) orelse return error.Unsupported));
    }

    /// Refuses a picture that is too large before its pixels are decoded.
    fn sized(loader: *Loader, w: c_int, h: c_int, set_size: *const fn (*Loader, c_int, c_int) callconv(.c) void) callconv(.c) void {
        if (w <= 0 or h <= 0 or @as(i64, w) * h > max_pixels) set_size(loader, 0, 0);
    }

    fn decode(gpa: std.mem.Allocator, bytes: Text) !Pixels {
        const lib = std.c.dlopen("libgdk_pixbuf-2.0.so.0", .{ .LAZY = true }) orelse return error.Unsupported;
        const objects = std.c.dlopen("libgobject-2.0.so.0", .{ .LAZY = true }) orelse return error.Unsupported;
        const new = try symbol(lib, fn () callconv(.c) ?*Loader, "gdk_pixbuf_loader_new");
        const write = try symbol(lib, fn (*Loader, [*]const u8, usize, ?*?*anyopaque) callconv(.c) c_int, "gdk_pixbuf_loader_write");
        const close = try symbol(lib, fn (*Loader, ?*?*anyopaque) callconv(.c) c_int, "gdk_pixbuf_loader_close");
        const set_size = try symbol(lib, fn (*Loader, c_int, c_int) callconv(.c) void, "gdk_pixbuf_loader_set_size");
        const get = try symbol(lib, fn (*Loader) callconv(.c) ?*Buf, "gdk_pixbuf_loader_get_pixbuf");
        const Int = fn (*Buf) callconv(.c) c_int;
        const get_width = try symbol(lib, Int, "gdk_pixbuf_get_width");
        const get_height = try symbol(lib, Int, "gdk_pixbuf_get_height");
        const get_stride = try symbol(lib, Int, "gdk_pixbuf_get_rowstride");
        const get_channels = try symbol(lib, Int, "gdk_pixbuf_get_n_channels");
        const get_bits = try symbol(lib, Int, "gdk_pixbuf_get_bits_per_sample");
        const get_pixels = try symbol(lib, fn (*Buf) callconv(.c) ?[*]const u8, "gdk_pixbuf_read_pixels");
        const unref = try symbol(objects, fn (*anyopaque) callconv(.c) void, "g_object_unref");
        const connect = try symbol(objects, fn (*anyopaque, [*:0]const u8, *const anyopaque, ?*const anyopaque, ?*const anyopaque, c_uint) callconv(.c) c_ulong, "g_signal_connect_data");

        const loader = new() orelse return error.Unsupported;
        defer unref(loader);
        _ = connect(loader, "size-prepared", &sized, set_size, null, 0);
        const written = write(loader, bytes.ptr, bytes.len, null) != 0;
        // A loader has to be closed, also after an error.
        if (close(loader, null) == 0 or !written) return error.Damaged;
        const buf = get(loader) orelse return error.Damaged;
        const w = get_width(buf);
        const h = get_height(buf);
        const stride = get_stride(buf);
        const channels = get_channels(buf);
        if (w <= 0 or h <= 0 or stride <= 0 or get_bits(buf) != 8 or @as(i64, w) * h > max_pixels) return error.Damaged;
        if (channels != 3 and channels != 4) return error.Damaged;
        const pixels = get_pixels(buf) orelse return error.Damaged;
        // The last row can end without padding.
        const len = @as(usize, @intCast(stride)) * @as(usize, @intCast(h - 1)) + @as(usize, @intCast(w * channels));
        return shrink(gpa, pixels[0..len], @intCast(w), @intCast(h), @intCast(stride), .{ 2, 1, 0, if (channels == 4) 3 else null });
    }
};

test "a WebP picture becomes a PNG of the same proportions, and damage is refused" {
    const gpa = std.testing.allocator;
    const file = @embedFile("testdata/picture.webp");
    const png = toPng(gpa, file) orelse return error.NotDecoded;
    defer gpa.free(png);
    const d = try ui.png.decode(gpa, png);
    defer d.deinit(gpa);
    try std.testing.expectEqual(1024, d.width);
    try std.testing.expectEqual(512, d.height);
    // Red on the left, half transparent blue on the right.
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, d.bgra[0..4].*);
    try std.testing.expectEqual([4]u8{ 128, 0, 0, 128 }, d.bgra[1023 * 4 ..][0..4].*);

    const animated = toPng(gpa, @embedFile("testdata/animated.webp")) orelse return error.NotDecoded;
    gpa.free(animated);
    for ([_]usize{ 0, 12, 20, 30, file.len / 2 }) |len| try std.testing.expect(toPng(gpa, file[0..len]) == null);
    try std.testing.expect(toPng(gpa, "\x89PNG\r\n\x1a\n and nothing that needs help") == null);
}

test "the system reads a BMP, or it is refused" {
    const gpa = std.testing.allocator;
    const png = toPng(gpa, @embedFile("testdata/picture.bmp")) orelse {
        if (builtin.os.tag == .macos) return error.NotDecoded;
        return error.SkipZigTest;
    };
    defer gpa.free(png);
    const d = try ui.png.decode(gpa, png);
    defer d.deinit(gpa);
    try std.testing.expectEqual(4, d.width);
    try std.testing.expectEqual(2, d.height);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, d.bgra[0..4].*);
}
