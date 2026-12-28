//! The pictures of formulas. A thread draws them, a few at a time, and until then and for a formula that
//! cannot be drawn, its Unicode text shows. Formulas are parts of messages, so all of it is wiped when freed.
const std = @import("std");
const ui = @import("nanoui").ui;
const ImageCache = @import("ImageCache.zig");
const MathRender = @import("../client/MathRender.zig");
const MathCache = @This();
const Text = []const u8;
const z = @import("../session.zig").zeroing_gpa;

/// At once. The others ask again in a later frame.
const max_wanted = 32;
/// NanoUI keeps no more than 1024 pixels a side, so a wider one is a little soft on dense screens.
const max_width = 2048;

/// Tests put another one here, or null for text only.
draw: ?MathRender.Drawer = if (@import("builtin").is_test) null else MathRender.native,
/// By `keyOf`. One without bytes cannot be drawn.
cache: ImageCache = .{ .cap_entries = 512 },
wanted: std.ArrayList(Item) = .empty,
job: ?*Job = null,
/// The colors of the text in the theme that the pictures are for.
ink: ?[2]ui.Color = null,

pub const Picture = struct {
    key: Text,
    entry: ImageCache.Entry,
    /// In points, like `baseline`, which is the distance from the top to the line that the text stands on.
    w: f32,
    h: f32,
    baseline: f32,

    /// `shrink` is at most 1.
    pub fn show(self: Picture, c: *ui.Context, shrink: f32) void {
        const index = c.nodes.items.len;
        if (!ui.image(c, .{ .key = self.key, .source = .{ .pixels = .{ .bgra = self.entry.bytes, .width = self.entry.width, .height = self.entry.height } }, .box = .{ .w = self.w * shrink, .h = self.h * shrink }, .radius = 0 })) return;
        // Between two pixels, it would be blurred.
        c.node(@intCast(index)).content.image.snap = true;
    }
};

const Item = struct {
    key: Text,
    request: MathRender.Request,
    result: ?MathRender.Picture = null,

    fn deinit(self: Item) void {
        z.free(self.key);
        z.free(self.request.tex);
        if (self.result) |picture| z.free(picture.bgra);
    }
};

const Job = struct {
    items: []Item,
    draw: MathRender.Drawer,
    is_done: std.atomic.Value(bool) = .init(false),
    is_unwanted: std.atomic.Value(bool) = .init(false),
    /// The thread and the cache. The last to leave frees it, so nobody waits for a slow formula.
    users: std.atomic.Value(u8) = .init(2),

    fn run(self: *Job) void {
        for (self.items) |*item| {
            if (self.is_unwanted.load(.monotonic)) break;
            item.result = self.draw(z, item.request) catch null;
        }
        self.is_done.store(true, .release);
        self.leave();
    }

    fn leave(self: *Job) void {
        if (self.users.fetchSub(1, .acq_rel) != 1) return;
        for (self.items) |item| item.deinit();
        z.free(self.items);
        z.destroy(self);
    }
};

/// Forgets all pictures. What NanoUI has of them goes with `ui.forgetPictures`.
pub fn deinit(self: *MathCache) void {
    self.clear();
    self.cache.deinit();
    self.wanted.deinit(z);
    self.* = .{ .draw = self.draw };
}

fn clear(self: *MathCache) void {
    if (self.job) |job| {
        job.is_unwanted.store(true, .monotonic);
        job.leave();
        self.job = null;
    }
    for (self.wanted.items) |item| item.deinit();
    self.wanted.clearRetainingCapacity();
    self.cache.clear();
}

/// Call once in every frame, before the messages. `ink` has the colors of the text in the theme.
pub fn update(self: *MathCache, c: *ui.Context, ink: [2]ui.Color) void {
    if (self.draw == null) return;
    if (self.ink) |old| if (!std.meta.eql(old, ink)) {
        self.clear();
        ui.forgetPictures(c);
    };
    self.ink = ink;
    if (self.job) |job| {
        if (!job.is_done.load(.acquire)) return c.frameIn(0.02);
        for (job.items) |item| self.keep(item);
        job.leave();
        self.job = null;
        c.changed = true;
    }
    if (self.wanted.items.len == 0) return;
    self.start() catch for (self.wanted.items) |item| {
        // Or every frame would try again.
        self.cache.putBroken(item.key);
        item.deinit();
    };
    self.wanted.clearRetainingCapacity();
    c.frameIn(0.02);
}

fn keep(self: *MathCache, item: Item) void {
    const picture = item.result orelse return self.cache.putBroken(item.key);
    if (!self.cache.putPixels(item.key, picture.bgra, picture.width, picture.height)) return self.cache.putBroken(item.key);
    self.cache.entries.getPtr(item.key).?.baseline = picture.baseline;
}

fn start(self: *MathCache) !void {
    const job = try z.create(Job);
    errdefer z.destroy(job);
    job.* = .{ .items = try z.dupe(Item, self.wanted.items), .draw = self.draw.? };
    errdefer z.free(job.items);
    const thread = try std.Thread.spawn(.{}, Job.run, .{job});
    thread.detach();
    self.job = job;
}

/// Null while there is none to draw. Only a formula that is `seen`, as of the last frame, gets drawn.
pub fn find(self: *MathCache, c: *ui.Context, tex: Text, display: bool, size: f32, color: ui.Color, seen: bool) ?Picture {
    if (self.draw == null) return null;
    // Few steps, so that nearly the same size is the same picture.
    const request: MathRender.Request = .{ .tex = tex, .display = display, .size = @round(size * 8) / 8, .scale = @round(c.scale * 64) / 64, .color = rgba(color), .max_width = max_width };
    const key = keyOf(c.alloc(), request) catch return null;
    if (self.cache.entries.get(key)) |entry| {
        if (seen) _ = self.cache.get(key);
        if (entry.bytes.len == 0) return null;
        return .{
            .key = key,
            .entry = entry,
            .w = @as(f32, @floatFromInt(entry.width)) / request.scale,
            .h = @as(f32, @floatFromInt(entry.height)) / request.scale,
            .baseline = entry.baseline / request.scale,
        };
    }
    // While a job runs, `update` looks again after a pause, and starts the next one then.
    if (seen and (self.want(key, request) catch false) and self.job == null) c.frameIn(0);
    return null;
}

/// Whether it is a new one.
fn want(self: *MathCache, key: Text, request: MathRender.Request) !bool {
    if (self.wanted.items.len == max_wanted) return false;
    for ([_][]const Item{ self.wanted.items, if (self.job) |job| job.items else &.{} }) |items| {
        for (items) |item| if (std.mem.eql(u8, item.key, key)) return false;
    }
    try self.wanted.ensureUnusedCapacity(z, 1);
    var item: Item = .{ .key = try z.dupe(u8, key), .request = request };
    errdefer z.free(item.key);
    item.request.tex = try z.dupe(u8, request.tex);
    self.wanted.appendAssumeCapacity(item);
    return true;
}

/// NanoUI knows the picture by it too. A strong hash, as others choose the formulas.
fn keyOf(a: std.mem.Allocator, request: MathRender.Request) error{OutOfMemory}!Text {
    var hash: [16]u8 = undefined;
    std.crypto.hash.Blake3.hash(request.tex, &hash, .{});
    return std.fmt.allocPrint(a, "math:{x}:{}:{d}:{x}:{d}", .{ hash, request.display, request.size, request.color, request.scale });
}

fn rgba(color: ui.Color) u32 {
    var out: u32 = 0;
    for ([_]f32{ color.r, color.g, color.b, color.a }) |part| out = out << 8 | @as(u32, @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255)));
    return out;
}
