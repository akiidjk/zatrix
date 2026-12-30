//! Bounded in-memory cache for fetched decodable images (PNG, JPEG, GIF) plus
//! small attachment helpers. All cached image bytes use `session.zeroing_gpa`, and pixels are wiped too,
//! so decrypted bytes are wiped on eviction and sign-out.
//!
//! NanoUI would decode a picture while it paints, which takes up to a second for a photo. So `draw`
//! hands it pixels, which a thread makes at the size they are shown.
const std = @import("std");
const matrix = @import("matrix");
const Cover = @import("../Cover.zig");
const MediaPlayer = @import("../MediaPlayer.zig");
const Recorder = @import("../Recorder.zig");
const ui = @import("nanoui").ui;
const session_mod = @import("../session.zig");
const Picture = @import("../Picture.zig");
const ImageCache = @This();
const Action = @import("../client/Action.zig");
const Text = []const u8;

pub const max_bytes: usize = 32 * 1024 * 1024;
pub const max_entries: usize = 64;
pub const max_entry_bytes: usize = 8 * 1024 * 1024;
/// For the pixels beside the `max_bytes` of files. What is on the screen stays even if it needs more.
pub const max_pixel_bytes: usize = 16 * 1024 * 1024;
/// NanoUI plays no larger GIF.
const max_moving_pixels = 1024 * 1024;

pub const Entry = struct {
    bytes: []u8,
    content_type: ?[]u8,
    /// Set for `bytes` that are decoded pixels.
    width: u32 = 0,
    height: u32 = 0,
    /// Of a formula, see `MathCache`.
    baseline: f32 = 0,
    /// The file in `bytes` as `draw` shows it.
    pixels: ?ui.DecodedImage = null,
    /// The longest side that `pixels` were asked for.
    pixel_side: u32 = 0,
    last_used: u64,
};

pub const AttachmentInfo = struct {
    msgtype: matrix.media_events.MediaMsgType,
    content_type: Text,
};

pub const StagedAttachment = struct {
    /// Only a name where `bytes` is set.
    path: []u8,
    filename: []u8,
    /// A pasted picture or a voice message, which are in no file.
    bytes: ?[]u8 = null,
    size: u64,
    msgtype: matrix.media_events.MediaMsgType,
    content_type: Text,
    width: ?u64 = null,
    height: ?u64 = null,
    /// Of a video.
    duration_ms: ?u64 = null,
    /// Of a voice message.
    voice: ?struct { duration_ms: u64, waveform: Recorder.Waveform } = null,
    /// The file or the cover of a video, for a preview. Null if it is nothing that can be shown.
    picture: ?[]u8 = null,
    /// Set while the picture is read and converted.
    loading: ?*Loading = null,
    /// The user sent it before that was done. It goes out with `Workspace.held_caption`.
    is_sent: bool = false,
    /// The preview is not the file, so its size says nothing.
    converted: bool = false,
    /// Tells pictures apart, also of the same path.
    id: u64 = 0,

    pub fn deinit(self: *StagedAttachment, gpa: std.mem.Allocator) void {
        for ([_]?[]u8{ self.bytes, self.picture }) |kept| if (kept) |bytes| session_mod.zeroing_gpa.free(bytes);
        if (self.loading) |job| {
            job.cancel.store(true, .release);
            job.leave();
        }
        gpa.free(self.path);
        gpa.free(self.filename);
        self.* = undefined;
    }

    /// Reads the picture on its own thread, as a disk can be slow. It comes through `poll`.
    pub fn loadPicture(self: *StagedAttachment, io: std.Io) void {
        self.loading = Loading.start(io, self.path, self.msgtype == .video);
    }

    /// What the composer shows of it.
    pub fn preview(self: *const StagedAttachment) ?Text {
        if (self.voice != null) return null;
        const bytes = self.picture orelse self.bytes orelse return null;
        return if (bytes.len <= max_entry_bytes) bytes else null;
    }

    /// True while the picture is on its way.
    pub fn poll(self: *StagedAttachment) bool {
        const job = self.loading orelse return false;
        if (!job.done.load(.acquire)) return true;
        self.picture = job.picture;
        job.picture = null;
        if (job.converted) {
            self.width = job.width;
            self.height = job.height;
            self.duration_ms = job.duration_ms;
            self.converted = true;
        }
        job.leave();
        self.loading = null;
        return false;
    }
};

/// Reads a picture on its own thread, which nobody has to wait for, and converts one that NanoUI
/// cannot draw. Of a video it makes the cover.
const Loading = struct {
    io: std.Io,
    path: []u8,
    is_video: bool,
    cancel: MediaPlayer.MediaBackend.Cancel = .init(false),
    picture: ?[]u8 = null,
    converted: bool = false,
    width: ?u64 = null,
    height: ?u64 = null,
    duration_ms: ?u64 = null,
    done: std.atomic.Value(bool) = .init(false),
    /// The thread and the attachment. The last to leave frees it.
    users: std.atomic.Value(u8) = .init(2),

    const z = session_mod.zeroing_gpa;

    fn start(io: std.Io, path: Text, is_video: bool) ?*Loading {
        const self = z.create(Loading) catch return null;
        self.* = .{ .io = io, .is_video = is_video, .path = z.dupe(u8, path) catch {
            z.destroy(self);
            return null;
        } };
        const thread = std.Thread.spawn(.{}, run, .{self}) catch {
            z.free(self.path);
            z.destroy(self);
            return null;
        };
        thread.detach();
        return self;
    }

    fn run(self: *Loading) void {
        self.load() catch {};
        self.done.store(true, .release);
        self.leave();
    }

    fn load(self: *Loading) !void {
        if (self.is_video) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, self.path, z, .limited(MediaPlayer.max_bytes));
            defer z.free(bytes);
            const cover = try Cover.make(z, self.io, bytes, &self.cancel);
            self.picture = cover.png;
            self.width = cover.width;
            self.height = cover.height;
            self.duration_ms = cover.duration_ms;
            self.converted = true;
            return;
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, self.path, z, .limited(max_entry_bytes));
        if (contentType(bytes) != null) {
            self.picture = bytes;
            return;
        }
        defer z.free(bytes);
        const result = try Picture.toPng(z, self.io, bytes) orelse return;
        self.picture = result.png;
        self.width = result.width;
        self.height = result.height;
        self.converted = true;
    }

    fn leave(self: *Loading) void {
        if (self.users.fetchSub(1, .acq_rel) != 1) return;
        if (self.picture) |bytes| z.free(bytes);
        z.free(self.path);
        z.destroy(self);
    }
};

/// Decodes one picture on its own thread, which nobody has to wait for.
const Decoding = struct {
    key: []u8,
    /// A copy, as the cache may drop its own meanwhile.
    bytes: []u8,
    side: u32,
    result: ?ui.DecodedImage = null,
    done: std.atomic.Value(bool) = .init(false),
    /// The thread and the cache. The last to leave frees it.
    users: std.atomic.Value(u8) = .init(2),

    const z = session_mod.zeroing_gpa;
    /// NanoUI wipes what it frees of a picture. The allocator of C would keep up to 100 MB of scratch
    /// memory for each of these threads after it ended.
    const pixel_gpa = std.heap.page_allocator;

    fn start(key: Text, bytes: Text, side: u32) !*Decoding {
        const self = try z.create(Decoding);
        errdefer z.destroy(self);
        const key_copy = try z.dupe(u8, key);
        errdefer z.free(key_copy);
        const bytes_copy = try z.dupe(u8, bytes);
        errdefer z.free(bytes_copy);
        self.* = .{ .key = key_copy, .bytes = bytes_copy, .side = side };
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.detach();
        return self;
    }

    fn run(self: *Decoding) void {
        self.result = ui.decodeImage(pixel_gpa, self.bytes, self.side) catch null;
        self.done.store(true, .release);
        self.leave();
    }

    fn leave(self: *Decoding) void {
        if (self.users.fetchSub(1, .acq_rel) != 1) return;
        if (self.result) |picture| picture.deinit(pixel_gpa);
        z.free(self.bytes);
        z.free(self.key);
        z.destroy(self);
    }
};

entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
total_bytes: usize = 0,
pixel_bytes: usize = 0,
clock: u64 = 0,
/// `clock` at the last `poll`. What was used since is on the screen.
frame_clock: u64 = 0,
cap_bytes: usize = max_bytes,
cap_pixel_bytes: usize = max_pixel_bytes,
cap_entries: usize = max_entries,
/// Only one, so no work waits for pictures that are scrolled away.
decoding: ?*Decoding = null,

pub fn deinit(self: *ImageCache) void {
    self.clear();
    self.entries.deinit(session_mod.zeroing_gpa);
    self.* = .{ .cap_bytes = self.cap_bytes, .cap_pixel_bytes = self.cap_pixel_bytes, .cap_entries = self.cap_entries };
}

pub fn clear(self: *ImageCache) void {
    const z = session_mod.zeroing_gpa;
    // Its thread wipes what it has once it is done.
    if (self.decoding) |job| job.leave();
    self.decoding = null;
    for (self.entries.keys(), self.entries.values()) |k, *v| {
        z.free(k);
        z.free(v.bytes);
        if (v.content_type) |ct| z.free(ct);
        self.dropPixels(v);
    }
    self.entries.clearRetainingCapacity();
    self.total_bytes = 0;
}

fn dropPixels(self: *ImageCache, entry: *Entry) void {
    const picture = entry.pixels orelse return;
    self.pixel_bytes -= picture.bgra.len;
    picture.deinit(Decoding.pixel_gpa);
    entry.pixels = null;
    entry.pixel_side = 0;
}

/// Takes over a picture that is decoded. Call it once a frame, before anything is drawn.
pub fn poll(self: *ImageCache) void {
    const on_screen = self.frame_clock;
    self.frame_clock = self.clock;
    const job = self.decoding orelse return;
    if (!job.done.load(.acquire)) return;
    self.decoding = null;
    defer job.leave();
    const entry = self.entries.getPtr(job.key) orelse return;
    const picture = job.result orelse {
        entry.pixel_side = job.side;
        if (entry.pixels != null) return;
        // Nobody can show it, as if it had come so.
        self.total_bytes -= entry.bytes.len;
        session_mod.zeroing_gpa.free(entry.bytes);
        entry.bytes = &.{};
        return;
    };
    job.result = null;
    self.dropPixels(entry);
    entry.pixels = picture;
    entry.pixel_side = job.side;
    self.pixel_bytes += picture.bgra.len;
    while (self.pixel_bytes > self.cap_pixel_bytes) {
        var oldest: ?*Entry = null;
        for (self.entries.values()) |*other| {
            if (other == entry or other.pixels == null or other.last_used > on_screen) continue;
            if (oldest == null or other.last_used < oldest.?.last_used) oldest = other;
        }
        self.dropPixels(oldest orelse break);
    }
}

/// The size of a picture in pixels. Null if it is not there or cannot be shown.
pub fn sizeOf(self: *const ImageCache, c: *ui.Context, key: Text) ?ui.Size {
    const bytes = self.peek(key) orelse return null;
    // NanoUI remembers the size of one that turned out to be damaged.
    return if (bytes.len > 0) ui.imageSize(c, key, bytes) else null;
}

pub const Look = struct {
    box: ui.Size,
    radius: f32 = 8,
    part: [4]f32 = .{ 0, 0, 1, 1 },
    /// Whether it is on the screen. Only then it is decoded.
    in_view: bool,
};

/// Draws the picture, or keeps its place while it is decoded. False if there is none to draw.
pub fn draw(self: *ImageCache, c: *ui.Context, key: Text, look: Look) bool {
    const own = self.sizeOf(c, key) orelse return false;
    if (look.in_view) _ = self.get(key);
    const entry = self.entries.getPtr(key).?;
    // NanoUI needs the file of a GIF to play it. It is small enough to be decoded at once.
    if (isGif(entry.bytes) and own.w * own.h <= max_moving_pixels)
        return ui.image(c, .{ .key = key, .bytes = entry.bytes, .box = look.box, .radius = look.radius, .part = look.part });

    const side = neededSide(c, own, look);
    if (entry.pixel_side < side and look.in_view) {
        if (self.decoding == null) self.decoding = Decoding.start(key, entry.bytes, side) catch null;
        c.frameIn(0.02);
    }
    const p = entry.pixels orelse {
        ui.div(c).size(look.box.w, look.box.h).rounded(look.radius).bg(c.theme.surface).end();
        return true;
    };
    // One of another size is another picture for NanoUI.
    return ui.image(c, .{ .key = c.print("{s}#{d}x{d}", .{ key, p.w, p.h }), .source = .{ .pixels = p.pixels() }, .box = look.box, .radius = look.radius, .part = look.part });
}

/// The longest side in pixels that NanoUI would keep for this box, but not more than the picture has.
fn neededSide(c: *ui.Context, own: ui.Size, look: Look) u32 {
    const w = look.box.w / @max(look.part[2] - look.part[0], 0.01);
    const h = look.box.h / @max(look.part[3] - look.part[1], 0.01);
    const wanted = @min(@ceil(@max(w, h) * c.scale), @max(own.w, own.h));
    return @min(@as(u32, @trunc(@max(1, wanted))), c.text.images.pictureLimit());
}

pub fn get(self: *ImageCache, key: Text) ?Text {
    const entry = self.entries.getPtr(key) orelse return null;
    self.clock +%= 1;
    entry.last_used = self.clock;
    return entry.bytes;
}

/// Without counting as a use.
pub fn peek(self: *const ImageCache, key: Text) ?Text {
    return if (self.entries.get(key)) |entry| entry.bytes else null;
}

pub fn contains(self: *const ImageCache, key: Text) bool {
    return self.entries.contains(key);
}

/// Inserts a copy of `bytes` into the cache if it is a supported image format
/// and within `max_entry_bytes`. Evicts least-recently-used entries as needed.
pub fn put(self: *ImageCache, key: Text, bytes: Text, content_type: ?Text) bool {
    if (key.len == 0 or bytes.len == 0 or bytes.len > max_entry_bytes or bytes.len > self.cap_bytes) return false;
    if (!looksLikeSupportedImage(bytes, content_type)) return false;
    return self.insert(key, bytes, content_type, 0, 0);
}

/// Keeps a copy of a decoded picture, in premultiplied BGRA.
pub fn putPixels(self: *ImageCache, key: Text, bgra: Text, width: u32, height: u32) bool {
    return self.insert(key, bgra, null, width, height);
}

fn insert(self: *ImageCache, key: Text, bytes: Text, content_type: ?Text, width: u32, height: u32) bool {
    const z = session_mod.zeroing_gpa;
    if (self.entries.getPtr(key)) |existing| {
        const next_total = self.total_bytes - existing.bytes.len + bytes.len;
        const copy = z.dupe(u8, bytes) catch return false;
        const ct_copy: ?[]u8 = if (content_type) |ct| (z.dupe(u8, ct) catch {
            z.free(copy);
            return false;
        }) else null;
        self.dropPixels(existing);
        z.free(existing.bytes);
        if (existing.content_type) |old_ct| z.free(old_ct);
        existing.bytes = copy;
        existing.content_type = ct_copy;
        existing.width = width;
        existing.height = height;
        self.total_bytes = next_total;
        self.clock +%= 1;
        existing.last_used = self.clock;
        self.evict(key);
        return true;
    }

    const key_copy = z.dupe(u8, key) catch return false;
    errdefer z.free(key_copy);
    const bytes_copy = z.dupe(u8, bytes) catch return false;
    errdefer z.free(bytes_copy);
    const ct_copy: ?[]u8 = if (content_type) |ct| (z.dupe(u8, ct) catch return false) else null;
    errdefer if (ct_copy) |c| z.free(c);

    self.clock +%= 1;
    self.entries.put(z, key_copy, .{
        .bytes = bytes_copy,
        .content_type = ct_copy,
        .width = width,
        .height = height,
        .last_used = self.clock,
    }) catch return false;
    self.total_bytes += bytes_copy.len;
    self.evict(key_copy);
    return true;
}

/// Remembers that a picture cannot be shown, so nobody is asked to load it again.
pub fn putBroken(self: *ImageCache, key: Text) void {
    const z = session_mod.zeroing_gpa;
    if (self.entries.contains(key)) return;
    const copy = z.dupe(u8, key) catch return;
    self.clock +%= 1;
    self.entries.put(z, copy, .{ .bytes = &.{}, .content_type = null, .last_used = self.clock }) catch return z.free(copy);
    self.evict(copy);
}

fn evict(self: *ImageCache, keep_key: Text) void {
    const z = session_mod.zeroing_gpa;
    while (self.entries.count() > self.cap_entries or self.total_bytes > self.cap_bytes) {
        var oldest_idx: ?usize = null;
        var oldest_tick: u64 = std.math.maxInt(u64);
        for (self.entries.keys(), self.entries.values(), 0..) |k, v, idx| {
            if (std.mem.eql(u8, k, keep_key)) continue;
            if (oldest_idx == null or v.last_used < oldest_tick) {
                oldest_idx = idx;
                oldest_tick = v.last_used;
            }
        }
        const idx = oldest_idx orelse break;
        const k = self.entries.keys()[idx];
        const v = &self.entries.values()[idx];
        self.total_bytes -= v.bytes.len;
        self.dropPixels(v);
        z.free(k);
        z.free(v.bytes);
        if (v.content_type) |ct| z.free(ct);
        self.entries.swapRemoveAt(idx);
    }
}

/// Stable cache key for a plain or encrypted media source.
pub fn sourceKey(buf: []u8, source: matrix.media_events.Source) ?Text {
    return switch (source) {
        .plain => |uri| if (uri.bytes.len <= buf.len) blk: {
            @memcpy(buf[0..uri.bytes.len], uri.bytes);
            break :blk buf[0..uri.bytes.len];
        } else null,
        .encrypted => |file| blk: {
            const hex = std.fmt.bytesToHex(file.sha256, .lower);
            break :blk std.fmt.bufPrint(buf, "enc:{s}:{s}", .{ file.url, &hex }) catch null;
        },
    };
}

/// A server's version of a photo below this is hardly smaller.
const small_file_bytes = 128 * 1024;

/// How a list shows a picture: from `key`, for which `smaller` has to be fetched if it is set.
pub const Preview = struct { key: Text, smaller: ?Action.Smaller = null };

/// `box` is the most that the picture gets, in points. Null for a source without a key.
pub fn preview(self: *const ImageCache, buf: *[512]u8, content: matrix.media_events.MediaContent, box: ui.Size, scale: f32) ?Preview {
    const whole = sourceKey(buf[0..256], content.source) orelse return null;
    const wanted = smallerThan(content, box, scale) orelse return .{ .key = whole };
    // Another event can name the same file with another thumbnail, so an encrypted one has its own key.
    const key = if (wanted.file) |file|
        std.fmt.bufPrint(buf[256..], "small:{s}:{x}", .{ file.url, &file.sha256 }) catch return .{ .key = whole }
    else
        std.fmt.bufPrint(buf[256..], "small:{d}x{d}:{s}", .{ wanted.width, wanted.height, whole }) catch return .{ .key = whole };
    // Also one that cannot be shown, which the list then says.
    if (!self.contains(key) and self.contains(whole)) return .{ .key = whole };
    return .{ .key = key, .smaller = wanted };
}

/// Null if only the whole picture will do.
fn smallerThan(content: matrix.media_events.MediaContent, box: ui.Size, scale: f32) ?Action.Smaller {
    const info = content.info orelse matrix.media_events.MediaInfo{};
    const mimetype = info.mimetype orelse inferAttachment(content.filename orelse content.body).content_type;
    // One that moves would stand still.
    if (std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, mimetype, " \t"), "image/gif")) return null;
    var wanted: Action.Smaller = .{ .width = @trunc(@ceil(box.w * scale)), .height = @trunc(@ceil(box.h * scale)) };
    if (info.size) |size| if (size <= small_file_bytes) return null;
    if (info.w != null and info.h != null and info.w.? <= wanted.width and info.h.? <= wanted.height) return null;
    if (content.source == .encrypted) wanted.file = switch (info.thumbnail_source orelse return null) {
        .encrypted => |file| file,
        // Anybody could have put it there, unlike what the key of the message protects.
        .plain => return null,
    };
    return wanted;
}

/// The size of the whole picture, as far as a smaller version of it and its sender tell.
pub fn wholeSize(small: ui.Size, info: ?matrix.media_events.MediaInfo) ui.Size {
    const told = info orelse return small;
    const longest: f32 = @floatFromInt(@max(told.w orelse 0, told.h orelse 0));
    const grown = @max(1, longest / @max(1, small.w, small.h));
    return .{ .w = small.w * grown, .h = small.h * grown };
}

pub fn looksLikeSupportedImage(bytes: Text, content_type: ?Text) bool {
    _ = content_type;
    return contentType(bytes) != null;
}

/// The type of a picture that can be drawn, by its first bytes.
pub fn contentType(bytes: Text) ?Text {
    return if (isPng(bytes)) "image/png" else if (isJpeg(bytes)) "image/jpeg" else if (isGif(bytes)) "image/gif" else null;
}

/// Whether the file has its end. Decoders of some systems take one that was cut off, and leave the rest empty.
pub fn hasEnd(bytes: Text) bool {
    const end = if (isPng(bytes)) "IEND\xae\x42\x60\x82" else if (isJpeg(bytes)) "\xff\xd9" else if (isGif(bytes)) ";" else return false;
    return std.mem.endsWith(u8, bytes, end);
}

pub fn isSupportedImageContent(content: matrix.media_events.MediaContent) bool {
    if (content.msgtype == .image) {
        if (content.info) |info| if (info.mimetype) |ct| {
            const base = std.mem.trim(u8, std.mem.sliceTo(ct, ';'), " \t\r\n");
            return std.ascii.eqlIgnoreCase(base, "image/png") or
                std.ascii.eqlIgnoreCase(base, "image/jpeg") or
                std.ascii.eqlIgnoreCase(base, "image/jpg") or
                std.ascii.eqlIgnoreCase(base, "image/gif") or Picture.knows(base);
        };
        return true;
    }
    return false;
}

fn isPng(bytes: Text) bool {
    return bytes.len >= 24 and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") and std.mem.eql(u8, bytes[12..16], "IHDR");
}

fn isJpeg(bytes: Text) bool {
    return bytes.len >= 4 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff;
}

fn isGif(bytes: Text) bool {
    return bytes.len >= 6 and (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a"));
}

/// The largest box with the proportions of the picture that fits `max_w` × `max_h`. A small picture
/// is not enlarged. Without a size, a box to wait in.
pub fn fittedBox(raw_w: ?u64, raw_h: ?u64, max_w: f32, max_h: f32) ui.Size {
    const w: f32 = @floatFromInt(raw_w orelse 0);
    const h: f32 = @floatFromInt(raw_h orelse 0);
    if (w == 0 or h == 0) return .{ .w = @min(max_w, 240), .h = @min(max_h, 140) };
    const scale = @min(1.0, @min(max_w / w, max_h / h));
    // A line of pixels stays visible.
    return .{ .w = @max(1, @round(w * scale)), .h = @max(1, @round(h * scale)) };
}

/// The middle square of a picture, as `ui.image` takes it.
pub fn middle(size: ui.Size) [4]f32 {
    const x = if (size.w > size.h) (1 - size.h / size.w) / 2 else 0;
    const y = if (size.h > size.w) (1 - size.w / size.h) / 2 else 0;
    return .{ x, y, 1 - x, 1 - y };
}

/// A square that the picture covers. False if it cannot be read.
pub fn thumbnail(self: *ImageCache, c: *ui.Context, key: Text, side: f32, radius: f32, in_view: bool) bool {
    const own = self.sizeOf(c, key) orelse return false;
    return self.draw(c, key, .{ .box = .{ .w = side, .h = side }, .radius = radius, .part = middle(own), .in_view = in_view });
}

const Known = struct { ext: Text, info: AttachmentInfo };
const known_files = [_]Known{
    .{ .ext = "png", .info = .{ .msgtype = .image, .content_type = "image/png" } },
    .{ .ext = "jpg", .info = .{ .msgtype = .image, .content_type = "image/jpeg" } },
    .{ .ext = "jpeg", .info = .{ .msgtype = .image, .content_type = "image/jpeg" } },
    .{ .ext = "gif", .info = .{ .msgtype = .image, .content_type = "image/gif" } },
    .{ .ext = "webp", .info = .{ .msgtype = .image, .content_type = "image/webp" } },
    .{ .ext = "svg", .info = .{ .msgtype = .image, .content_type = "image/svg+xml" } },
    .{ .ext = "bmp", .info = .{ .msgtype = .image, .content_type = "image/bmp" } },
    .{ .ext = "mp4", .info = .{ .msgtype = .video, .content_type = "video/mp4" } },
    .{ .ext = "webm", .info = .{ .msgtype = .video, .content_type = "video/webm" } },
    .{ .ext = "mov", .info = .{ .msgtype = .video, .content_type = "video/quicktime" } },
    .{ .ext = "mkv", .info = .{ .msgtype = .video, .content_type = "video/x-matroska" } },
    .{ .ext = "mp3", .info = .{ .msgtype = .audio, .content_type = "audio/mpeg" } },
    .{ .ext = "ogg", .info = .{ .msgtype = .audio, .content_type = "audio/ogg" } },
    .{ .ext = "opus", .info = .{ .msgtype = .audio, .content_type = "audio/opus" } },
    .{ .ext = "flac", .info = .{ .msgtype = .audio, .content_type = "audio/flac" } },
    .{ .ext = "wav", .info = .{ .msgtype = .audio, .content_type = "audio/wav" } },
    .{ .ext = "m4a", .info = .{ .msgtype = .audio, .content_type = "audio/mp4" } },
    .{ .ext = "pdf", .info = .{ .msgtype = .file, .content_type = "application/pdf" } },
    .{ .ext = "txt", .info = .{ .msgtype = .file, .content_type = "text/plain" } },
    .{ .ext = "md", .info = .{ .msgtype = .file, .content_type = "text/markdown" } },
    .{ .ext = "json", .info = .{ .msgtype = .file, .content_type = "application/json" } },
    .{ .ext = "zip", .info = .{ .msgtype = .file, .content_type = "application/zip" } },
};

/// The endings of the files that go out as pictures or videos.
pub const picture_extensions: []const Text = blk: {
    var found: []const Text = &.{};
    for (known_files) |item| if (item.info.msgtype == .image or item.info.msgtype == .video) {
        found = found ++ .{item.ext};
    };
    break :blk found;
};

pub fn inferAttachment(path: Text) AttachmentInfo {
    const ext_raw = std.fs.path.extension(path);
    const ext = if (ext_raw.len > 0 and ext_raw[0] == '.') ext_raw[1..] else ext_raw;
    for (known_files) |item| {
        if (std.ascii.eqlIgnoreCase(ext, item.ext)) return item.info;
    }
    return .{ .msgtype = .file, .content_type = "application/octet-stream" };
}

pub fn readFileSize(io: std.Io, path: Text) !u64 {
    // Not opened, as a pipe would wait for its writer.
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind != .file) return error.NotRegularFile;
    return stat.size;
}

/// Converts a `file://` URL from a drop event into a local path, decoding `%XX`.
/// Handles both POSIX (`file:///tmp/a.png`) and RFC 8089 Windows (`file:///C:/a.png`) URLs.
/// Returns null for non-file URLs or malformed input.
pub fn pathFromDropUrl(gpa: std.mem.Allocator, raw: Text) !?[]u8 {
    if (raw.len == 0) return null;
    if (!std.mem.startsWith(u8, raw, "file://")) {
        if (std.fs.path.isAbsolute(raw)) return try gpa.dupe(u8, raw);
        return null;
    }
    var rest = raw["file://".len..];
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    const has_drive_prefix = rest.len >= 3 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and (rest[2] == '/' or rest[2] == '\\');
    if (rest.len == 0 or (rest[0] != '/' and !has_drive_prefix)) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%') {
            if (i + 2 >= rest.len) return error.InvalidUri;
            const hi = std.fmt.charToDigit(rest[i + 1], 16) catch return error.InvalidUri;
            const lo = std.fmt.charToDigit(rest[i + 2], 16) catch return error.InvalidUri;
            const decoded = (hi << 4) | lo;
            if (decoded == 0) return error.InvalidUri;
            try out.append(gpa, decoded);
            i += 2;
        } else {
            if (rest[i] == 0) return error.InvalidUri;
            try out.append(gpa, rest[i]);
        }
    }
    // Strip the RFC 8089 leading slash before a Windows drive letter (`/C:/...` -> `C:/...`).
    if (out.items.len >= 3 and out.items[0] == '/' and std.ascii.isAlphabetic(out.items[1]) and out.items[2] == ':' and
        (out.items.len == 3 or out.items[3] == '/' or out.items[3] == '\\'))
    {
        _ = out.orderedRemove(0);
    }
    return try out.toOwnedSlice(gpa);
}

test "ImageCache enforces byte and entry caps with LRU eviction and wipes on clear" {
    var px = [_]u8{ 255, 0, 0, 255 };
    const png_1 = try ui.png.encode(std.testing.allocator, .{ .bytes = &px, .width = 1, .height = 1 });
    defer std.testing.allocator.free(png_1);

    var cache: ImageCache = .{ .cap_bytes = png_1.len * 2, .cap_entries = 2 };
    defer cache.deinit();

    try std.testing.expect(cache.put("mxc://a/1", png_1, "image/png"));
    try std.testing.expect(cache.put("mxc://a/2", png_1, "image/png"));
    try std.testing.expectEqual(@as(usize, 2), cache.entries.count());

    // Touch key 1 so key 2 becomes LRU.
    try std.testing.expect(cache.get("mxc://a/1") != null);
    try std.testing.expect(cache.put("mxc://a/3", png_1, "image/png"));
    try std.testing.expect(cache.contains("mxc://a/1"));
    try std.testing.expect(!cache.contains("mxc://a/2"));
    try std.testing.expect(cache.contains("mxc://a/3"));

    // Reject non-image bytes even when content_type claims an image MIME type.
    try std.testing.expect(!cache.put("mxc://a/bad", "not an image", "text/plain"));
    try std.testing.expect(!cache.put("mxc://a/spoof", "not really a png", "image/png"));

    cache.clear();
    try std.testing.expectEqual(@as(usize, 0), cache.entries.count());
    try std.testing.expectEqual(@as(usize, 0), cache.total_bytes);
}

test "inferAttachment, fittedBox, and pathFromDropUrl behave accurately" {
    const img = inferAttachment("/tmp/photo.PNG");
    try std.testing.expectEqual(matrix.media_events.MediaMsgType.image, img.msgtype);
    try std.testing.expectEqualStrings("image/png", img.content_type);

    const aud = inferAttachment("note.opus");
    try std.testing.expectEqual(matrix.media_events.MediaMsgType.audio, aud.msgtype);
    try std.testing.expectEqualStrings("audio/opus", aud.content_type);

    const vid = inferAttachment("clip.mp4");
    try std.testing.expectEqual(matrix.media_events.MediaMsgType.video, vid.msgtype);
    try std.testing.expectEqualStrings("video/mp4", vid.content_type);

    const bin = inferAttachment("archive.bin");
    try std.testing.expectEqual(matrix.media_events.MediaMsgType.file, bin.msgtype);
    try std.testing.expectEqualStrings("application/octet-stream", bin.content_type);

    const box = fittedBox(800, 400, 320, 220);
    try std.testing.expectEqual(@as(f32, 320), box.w);
    try std.testing.expectEqual(@as(f32, 160), box.h);
    // Proportions hold for every shape, and nothing grows.
    try std.testing.expectEqual(ui.Size{ .w = 22, .h = 220 }, fittedBox(100, 1000, 320, 220));
    try std.testing.expectEqual(ui.Size{ .w = 16, .h = 8 }, fittedBox(16, 8, 320, 220));
    try std.testing.expectEqual(ui.Size{ .w = 320, .h = 1 }, fittedBox(20_000, 3, 320, 220));
    try std.testing.expectEqual([4]f32{ 0.25, 0, 0.75, 1 }, middle(.{ .w = 200, .h = 100 }));
    try std.testing.expectEqual([4]f32{ 0, 0.25, 1, 0.75 }, middle(.{ .w = 100, .h = 200 }));

    const decoded = (try pathFromDropUrl(std.testing.allocator, "file:///tmp/my%20photo.png")).?;
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("/tmp/my photo.png", decoded);

    const win_decoded = (try pathFromDropUrl(std.testing.allocator, "file:///C:/Users/my%20photo.png")).?;
    defer std.testing.allocator.free(win_decoded);
    try std.testing.expectEqualStrings("C:/Users/my photo.png", win_decoded);

    const win_enc_colon = (try pathFromDropUrl(std.testing.allocator, "file:///D%3A/a/sample.png")).?;
    defer std.testing.allocator.free(win_enc_colon);
    try std.testing.expectEqualStrings("D:/a/sample.png", win_enc_colon);

    try std.testing.expectError(error.InvalidUri, pathFromDropUrl(std.testing.allocator, "file:///tmp/bad%00.png"));
    try std.testing.expectError(error.InvalidUri, pathFromDropUrl(std.testing.allocator, "file:///tmp/trunc%2"));
}
