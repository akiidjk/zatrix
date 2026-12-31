//! Turns pictures that NanoUI cannot draw itself into PNG: WebP with libwebp, and AVIF, HEIC, JPEG XL,
//! TIFF and BMP with what the system brings (gdk-pixbuf on Linux, ImageIO on macOS). SVG too, on Linux.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const Text = []const u8;

/// The longest side of the result, as NanoUI draws no more.
const max_side = 1024;
/// A small file can claim a huge picture.
const max_pixels = 50_000_000;

const Kind = enum { webp, avif, heic, jxl, tiff, bmp, svg };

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
    return if (isSvg(bytes)) .svg else null;
}

fn isSvg(bytes: Text) bool {
    const text = std.mem.trimStart(u8, bytes[if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0..], " \t\r\n");
    if (std.mem.startsWith(u8, text, "<svg")) return true;
    const has_prolog = for ([_]Text{ "<?xml", "<!--", "<!DOCTYPE svg" }) |start| {
        if (std.mem.startsWith(u8, text, start)) break true;
    } else false;
    return has_prolog and std.mem.find(u8, text[0..@min(text.len, 4096)], "<svg") != null;
}

/// Whether a picture of this MIME type has a chance to be shown here.
pub fn knows(mime: Text) bool {
    if (std.ascii.eqlIgnoreCase(mime, "image/webp")) return true;
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return false;
    return for ([_]Text{ "image/avif", "image/heic", "image/heif", "image/jxl", "image/tiff", "image/bmp" }) |known| {
        if (std.ascii.eqlIgnoreCase(mime, known)) break true;
    } else false;
}

/// A PNG, scaled down to what can be drawn, and the size of the picture it was made from.
pub const Converted = struct { png: []u8, width: ?u64, height: ?u64 };

/// Null if the picture is of another format, damaged, or the system cannot read it. Runs on any thread.
pub fn toPng(gpa: std.mem.Allocator, io: std.Io, bytes: Text) std.Io.Cancelable!?Converted {
    const kind = detect(bytes) orelse return null;
    // gdk-pixbuf aborts the process on some pictures, so it gets its own. A test has no such mode.
    if (kind != .webp and builtin.os.tag == .linux and !builtin.is_test) {
        return ask(gpa, io, &.{ "/proc/self/exe", helper_flag }, bytes) catch |err| if (err == error.Canceled) error.Canceled else null;
    }
    return convert(gpa, kind, bytes) catch null;
}

fn convert(gpa: std.mem.Allocator, kind: Kind, bytes: Text) !Converted {
    const picture = try if (kind == .webp)
        webp(gpa, bytes)
    else switch (builtin.os.tag) {
        .linux => Pixbuf.decode(gpa, bytes),
        .macos => native(gpa, bytes),
        else => error.Unsupported,
    };
    defer gpa.free(picture.bgra);
    return .{
        .png = try ui.png.encode(gpa, .{ .bytes = picture.bgra, .width = picture.width, .height = picture.height }),
        .width = picture.full_width,
        .height = picture.full_height,
    };
}

/// The argument that makes this program convert one picture from its input to its output. The next one
/// is the directory for temporary files.
pub const helper_flag = "--convert-picture";
const max_file = 128 * 1024 * 1024;

extern "c" fn alarm(seconds: c_uint) c_uint;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// The whole work of the helper. The answer is the size, then the PNG.
pub fn serve(gpa: std.mem.Allocator, io: std.Io, scratch: [:0]const u8) !void {
    if (builtin.os.tag != .linux) return error.Unsupported;
    // Loaders can write the picture to a file, which `ask` deletes.
    if (setenv("TMPDIR", scratch, 1) != 0) return error.OutOfMemory;
    // A hostile picture may cost neither the memory nor the time of the user. A dump would hold it.
    try std.posix.setrlimit(.AS, .{ .cur = 2 << 30, .max = 2 << 30 });
    try std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 });
    _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    _ = alarm(20);
    var buffer: [4096]u8 = undefined;
    var in = std.Io.File.stdin().reader(io, &buffer);
    const bytes = try in.interface.allocRemaining(gpa, .limited(max_file));
    defer gpa.free(bytes);
    const done = try convert(gpa, detect(bytes) orelse return error.Unsupported, bytes);
    defer gpa.free(done.png);
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(done.width orelse 0), .little);
    std.mem.writeInt(u32, head[4..8], @intCast(done.height orelse 0), .little);
    try std.Io.File.stdout().writeStreamingAll(io, &head);
    try std.Io.File.stdout().writeStreamingAll(io, done.png);
}

/// A new directory that only this user can enter, away from the disk if possible.
fn scratchDir(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    for ([_]?[*:0]const u8{ std.c.getenv("XDG_RUNTIME_DIR"), std.c.getenv("TMPDIR"), "/tmp" }) |root| {
        const base = std.mem.span(root orelse continue);
        if (!std.fs.path.isAbsolute(base)) continue;
        const path = try std.fmt.allocPrint(gpa, "{s}/zatrix-{x}", .{ base, &random });
        if (std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700))) |_| return path else |err| {
            gpa.free(path);
            if (err == error.Canceled) return error.Canceled;
        }
    }
    return error.NoScratchDir;
}

/// Has `argv` convert the picture, with a directory of its own as the last argument. Whatever happens
/// to it, this process goes on and nothing of the picture stays on the disk.
fn ask(gpa: std.mem.Allocator, io: std.Io, argv: []const Text, bytes: Text) !Converted {
    const scratch = try scratchDir(gpa, io);
    defer gpa.free(scratch);
    defer {
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
    }
    const all = try std.mem.concat(gpa, Text, &.{ argv, &.{scratch} });
    defer gpa.free(all);
    var child = try @import("sandbox.zig").spawn(io, .{ .argv = all, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, bytes);
    child.stdin.?.close(io);
    child.stdin = null;
    var buffer: [4096]u8 = undefined;
    var out = child.stdout.?.reader(io, &buffer);
    const head = (out.interface.takeArray(8) catch |err| return readError(&out, err)).*;
    const png = out.interface.allocRemaining(gpa, .limited(max_side * max_side * 5)) catch |err| return readError(&out, err);
    errdefer gpa.free(png);
    // It closed its output, so it is about to end. A cancelled wait would never reap it.
    const old = io.swapCancelProtection(.blocked);
    const waited = child.wait(io);
    _ = io.swapCancelProtection(old);
    const term = try waited;
    if (!term.success() or !std.mem.startsWith(u8, png, "\x89PNG")) return error.Damaged;
    return .{ .png = png, .width = std.mem.readInt(u32, head[0..4], .little), .height = std.mem.readInt(u32, head[4..8], .little) };
}

fn readError(out: *const std.Io.File.Reader, err: anyerror) anyerror {
    return if (err == error.ReadFailed) out.err orelse err else err;
}

/// Premultiplied BGRA without padding, and the size before it was scaled down, if known.
const Pixels = struct { bgra: []u8, width: u32, height: u32, full_width: ?u64, full_height: ?u64 };

fn native(gpa: std.mem.Allocator, bytes: Text) !Pixels {
    const d = try ui.decodeImage(gpa, bytes, max_side);
    return .{ .bgra = d.bgra, .width = d.w, .height = d.h, .full_width = null, .full_height = null };
}

extern fn WebPGetInfo(data: [*]const u8, size: usize, width: *c_int, height: *c_int) c_int;
extern fn WebPDecodeBGRAInto(data: [*]const u8, size: usize, out: [*]u8, out_size: usize, stride: c_int) ?[*]u8;

fn webp(gpa: std.mem.Allocator, file: Text) !Pixels {
    const frame = firstFrame(file);
    var w: c_int = 0;
    var h: c_int = 0;
    if (WebPGetInfo(frame.data.ptr, frame.data.len, &w, &h) == 0 or w <= 0 or h <= 0) return error.Damaged;
    const width: u32 = frame.width orelse @intCast(w);
    const height: u32 = frame.height orelse @intCast(h);
    if (@as(u64, width) * height > max_pixels) return error.TooLarge;
    if (@as(u64, frame.x) + @as(u32, @intCast(w)) > width or @as(u64, frame.y) + @as(u32, @intCast(h)) > height) return error.Damaged;
    const stride = @as(usize, width) * 4;
    const full = try gpa.alloc(u8, stride * height);
    defer gpa.free(full);
    @memset(full, 0);
    const at = full[stride * frame.y + frame.x * 4 ..];
    if (WebPDecodeBGRAInto(frame.data.ptr, frame.data.len, at.ptr, at.len, @intCast(stride)) == null) return error.Damaged;
    return shrink(gpa, full, width, height, stride, .{ 0, 1, 2, 3 });
}

/// Where the picture is on its canvas. Without a canvas, it is all there is.
const Frame = struct { data: Text, x: u32 = 0, y: u32 = 0, width: ?u32 = null, height: ?u32 = null };

/// libwebp's plain decoder refuses animations, but takes the data of a single frame.
fn firstFrame(file: Text) Frame {
    var frame: Frame = .{ .data = file };
    var at: usize = 12;
    while (at + 8 <= file.len) {
        const len = std.mem.readInt(u32, file[at + 4 ..][0..4], .little);
        const data = file[at + 8 ..];
        if (len > data.len) break;
        const chunk = file[at..][0..4];
        if (std.mem.eql(u8, chunk, "VP8X") and len >= 10) {
            frame.width = @as(u32, std.mem.readInt(u24, data[4..7], .little)) + 1;
            frame.height = @as(u32, std.mem.readInt(u24, data[7..10], .little)) + 1;
        } else if (std.mem.eql(u8, chunk, "ANMF")) {
            if (len <= 16) break;
            frame.x = @as(u32, std.mem.readInt(u24, data[0..3], .little)) * 2;
            frame.y = @as(u32, std.mem.readInt(u24, data[3..6], .little)) * 2;
            frame.data = data[16..len];
            return frame;
        }
        at += 8 + @as(usize, len) + (len & 1);
    }
    return frame;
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
    return .{ .bgra = out, .width = nw, .height = nh, .full_width = w, .full_height = h };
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
    const io = std.testing.io;
    const file = @embedFile("testdata/picture.webp");
    const done = try toPng(gpa, io, file) orelse return error.NotDecoded;
    defer gpa.free(done.png);
    const d = try ui.png.decode(gpa, done.png);
    defer d.deinit(gpa);
    try std.testing.expectEqual(1024, d.width);
    try std.testing.expectEqual(512, d.height);
    try std.testing.expect(done.width.? > 1024 and done.width.? == done.height.? * 2);
    // Red on the left, half transparent blue on the right.
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, d.bgra[0..4].*);
    try std.testing.expectEqual([4]u8{ 128, 0, 0, 128 }, d.bgra[1023 * 4 ..][0..4].*);
    for ([_]usize{ 0, 12, 20, 30, file.len / 2 }) |len| try std.testing.expect(try toPng(gpa, io, file[0..len]) == null);
    try std.testing.expect(try toPng(gpa, io, "\x89PNG\r\n\x1a\n and nothing that needs help") == null);
}

test "an animation shows its first frame in its place on the canvas, whatever the file claims" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const file = @embedFile("testdata/animated.webp");
    var bytes: [file.len]u8 = file.*;
    const canvas = std.mem.find(u8, file, "VP8X").? + 12;
    const first = try toPng(gpa, io, file) orelse return error.NotDecoded;
    gpa.free(first.png);
    // A canvas twice as wide, with the frame at its left.
    std.mem.writeInt(u24, bytes[canvas..][0..3], @intCast(first.width.? * 2 - 1), .little);
    const wide = try toPng(gpa, io, &bytes) orelse return error.NotDecoded;
    defer gpa.free(wide.png);
    try std.testing.expectEqual(first.width.? * 2, wide.width.?);
    try std.testing.expectEqual(first.height.?, wide.height.?);
    const d = try ui.png.decode(gpa, wide.png);
    defer d.deinit(gpa);
    try std.testing.expectEqual(0, d.bgra[(d.width - 1) * 4 + 3]);
    // More pixels than allowed.
    @memset(bytes[canvas..][0..6], 0xff);
    try std.testing.expect(try toPng(gpa, io, &bytes) == null);
    // No damage may crash.
    for (0..file.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |flip| {
        bytes = file.*;
        bytes[i] ^= flip;
        if (try toPng(gpa, io, &bytes)) |done| gpa.free(done.png);
    };
}

test "a helper that dies, fails or talks nonsense costs only the picture" {
    if (builtin.os.tag != .linux) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const large: [200_000]u8 = @splat('x');
    for ([_]Text{ "kill -ABRT $$", "cat >/dev/null; kill -ABRT $$", "cat", "exit 0", "cat >/dev/null; printf '12345678\\211PNG'; exit 1" }) |script| {
        if (ask(gpa, io, &.{ "/bin/sh", "-c", script }, &large)) |done| {
            gpa.free(done.png);
            return error.Accepted;
        } else |_| {}
    }
    const done = try ask(gpa, io, &.{ "/bin/sh", "-c", "cat >/dev/null; printf '\\001\\0\\0\\0\\002\\0\\0\\0\\211PNG'" }, &large);
    defer gpa.free(done.png);
    try std.testing.expect(done.width.? == 1 and done.height.? == 2);
}

test "a helper leaves no file behind when it dies or is cancelled" {
    if (builtin.os.tag != .linux) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const note = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/dir", .{tmp.sub_path});
    defer gpa.free(note);
    for ([_]Text{ "kill -KILL $$", "exec sleep 60" }, [_]anyerror{ error.EndOfStream, error.Canceled }) |end, expected| {
        const script = try std.fmt.allocPrint(gpa, "cat >\"$0/picture\"; stat -c %a \"$0\" >{s}.part; echo \"$0\" >>{s}.part; mv {s}.part {s}; {s}", .{ note, note, note, note, end });
        defer gpa.free(script);
        var asked = try io.concurrent(ask, .{ gpa, io, &[_]Text{ "/bin/sh", "-c", script }, "secret" });
        const path = for (0..2000) |_| {
            break tmp.dir.readFileAlloc(io, "dir", gpa, .limited(4096)) catch {
                try std.Io.sleep(io, .fromMilliseconds(5), .awake);
                continue;
            };
        } else "";
        defer gpa.free(path);
        const result = if (expected == error.Canceled) asked.cancel(io) else asked.await(io);
        try std.testing.expectError(expected, result);
        try std.testing.expect(std.mem.startsWith(u8, path, "700\n/"));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, std.mem.trim(u8, path[4..], "\n"), .{}));
        try tmp.dir.deleteFile(io, "dir");
    }
}

test "an SVG is known by its content, and the system draws it or it is refused" {
    const gpa = std.testing.allocator;
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"4\"><rect width=\"8\" height=\"4\" fill=\"#f00\"/></svg>";
    for ([_]Text{ svg, "\xef\xbb\xbf\n" ++ svg, "<?xml version=\"1.0\"?>\n<!-- made by hand -->\n" ++ svg }) |file| try std.testing.expectEqual(.svg, detect(file).?);
    for ([_]Text{ "<html><body><svg></svg></body></html>", "<?xml version=\"1.0\"?><feed></feed>" }) |file| try std.testing.expectEqual(null, detect(file));
    const done = try toPng(gpa, std.testing.io, svg) orelse return error.SkipZigTest;
    defer gpa.free(done.png);
    const d = try ui.png.decode(gpa, done.png);
    defer d.deinit(gpa);
    try std.testing.expectEqual(8, d.width);
    try std.testing.expectEqual(4, d.height);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, d.bgra[0..4].*);
}

test "the system reads a BMP, or it is refused" {
    const gpa = std.testing.allocator;
    const done = try toPng(gpa, std.testing.io, @embedFile("testdata/picture.bmp")) orelse {
        if (builtin.os.tag == .macos) return error.NotDecoded;
        return error.SkipZigTest;
    };
    defer gpa.free(done.png);
    const d = try ui.png.decode(gpa, done.png);
    defer d.deinit(gpa);
    try std.testing.expectEqual(4, d.width);
    try std.testing.expectEqual(2, d.height);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, d.bgra[0..4].*);
}
