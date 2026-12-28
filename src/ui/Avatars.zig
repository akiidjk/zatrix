//! The pictures of users, as small as they are drawn. A user without one, or whose picture is not
//! loaded, has an initial instead.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const ImageCache = @import("ImageCache.zig");
const Avatars = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Twice the largest one drawn, for dense screens.
const pixels = 96;
const max_loading = 2;

/// Decoded pictures, so that a GIF stands still.
cache: ImageCache = .{ .cap_entries = 512 },
/// Hashes of the pictures asked for. One that fails is not asked for again in this session.
asked: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// The running requests.
loading: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// Null in a preview. Set for the frame, like `room`.
worker: ?*Inbox.Worker = null,
/// The pictures in the shown room, by user.
room: ?*const std.StringHashMapUnmanaged(Text) = null,
/// Whether pictures load without being asked for.
load: bool = true,

pub fn deinit(self: *Avatars) void {
    self.cache.deinit();
    self.asked.deinit(gpa);
    self.loading.deinit(gpa);
    self.* = .{};
}

/// Fills the open `box`, a square of `side`, for a user of the shown room.
pub fn view(self: *Avatars, c: *ui.Context, box: ui.Div, user_id: Text, fallback: Text, side: f32, radius: f32, size: f32) void {
    const url = if (self.room) |urls| urls.get(user_id) else null;
    if (!self.picture(c, box, url, side, radius)) ui.text(c, fallback, .{ .size = size, .weight = .bold });
}

/// The tile of a room or a Space: its picture, or the letters of its name.
pub fn space(self: *Avatars, c: *ui.Context, sys: design.System, url: ?Text, title: Text, side: f32) void {
    const box = ui.div(c).size(side, side).rounded(sys.radius).bg(sys.tokens.surface_high).border(sys.tokens.outline_variant).borderW(1).center();
    defer box.end();
    if (!self.picture(c, box, url, side, sys.radius)) ui.text(c, @import("../Workspace.zig").monogram(c, title), .{ .size = @round(side * 0.38), .weight = .bold });
}

/// What stands before the name of a room: its picture and then the lock, or an icon if it has none.
pub fn roomMark(self: *Avatars, c: *ui.Context, sys: design.System, room_shown: Inbox.Room, side: f32) void {
    if (room_shown.avatar_url == null) return design.roomIcon(c, sys, room_shown.encrypted, room_shown.is_call, 16);
    self.space(c, sys, room_shown.avatar_url, room_shown.title, side);
    if (room_shown.encrypted) design.lock(c, sys, 14);
    if (room_shown.is_call) design.roomIcon(c, sys, false, true, 14);
}

/// False while there is no picture to draw.
pub fn picture(self: *Avatars, c: *ui.Context, box: ui.Div, url: ?Text, side: f32, radius: f32) bool {
    const uri = matrix.MxcUri.parse(url orelse return false) catch return false;
    // As of the last frame. Lists draw every row, and only what is seen may load.
    const rect = c.rects.get(c.node(box.index).id);
    const seen = if (rect) |r| r.y < c.size.h and r.y + r.h > 0 else false;
    // A message can show the same file in full.
    const key = c.print("avatar:{s}", .{uri.bytes});
    if (self.cache.entries.get(key)) |entry| {
        if (seen) _ = self.cache.get(key);
        return entry.bytes.len > 0 and ui.image(c, .{
            .key = key,
            .source = .{ .pixels = .{ .bgra = entry.bytes, .width = entry.width, .height = entry.height } },
            .box = .{ .w = side, .h = side },
            .radius = radius,
            .part = ImageCache.middle(.{ .w = @floatFromInt(entry.width), .h = @floatFromInt(entry.height) }),
        });
    }
    if (seen and self.load) self.request(uri, key);
    // The next frame knows whether it is seen.
    if (rect == null and self.load) c.frameIn(0);
    return false;
}

fn request(self: *Avatars, uri: matrix.MxcUri, key: Text) void {
    const worker = self.worker orelse return;
    // What failed with the connection may load once it is back.
    if (worker.offline) self.asked.clearRetainingCapacity();
    if (worker.offline or !worker.ready) return;
    // Other transfers wait in the same queue, and what is scrolled away need not load.
    if (self.loading.count() >= max_loading) return;
    const seen = self.asked.getOrPut(gpa, std.hash.Wyhash.hash(0, key)) catch return;
    if (seen.found_existing) return;
    const id = worker.submit(.{ .fetch_thumbnail = .{
        .content = .{ .msgtype = .image, .body = "", .source = .{ .plain = uri } },
        .width = pixels,
        .height = pixels,
        .method = .crop,
        .still = pixels,
    } }) orelse return;
    self.loading.put(gpa, id, {}) catch {};
}

/// Takes the answer to a request of this. False for any other action, which the caller keeps.
pub fn complete(self: *Avatars, action: *Inbox.Action) bool {
    if (!self.loading.remove(action.id)) return false;
    defer action.deinit();
    const outcome = action.outcome.?;
    const broken = outcome == .failed and outcome.failed.kind == .no_thumbnail;
    if (outcome != .still and !broken) return true;
    var buffer: [512]u8 = undefined;
    const key = std.fmt.bufPrint(&buffer, "avatar:{s}", .{action.request.fetch_thumbnail.content.source.plain.bytes}) catch return true;
    // Evicted later, it may load again.
    _ = self.asked.remove(std.hash.Wyhash.hash(0, key));
    if (broken or !self.cache.putPixels(key, outcome.still.bgra, outcome.still.width, outcome.still.height)) self.cache.putBroken(key);
    return true;
}
