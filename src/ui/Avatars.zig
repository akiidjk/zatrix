//! The pictures of users, as small as they are drawn. A user without one, or whose picture is not
//! loaded, has an initial instead. Custom emojis and the stickers to choose from are small and public
//! pictures too, so they load here as well.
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
/// From the disk nothing waits for long.
const max_loading_local = 16;

/// Decoded pictures, so that a GIF stands still.
cache: ImageCache = .{ .cap_entries = 512 },
/// Hashes of the pictures asked for. One that fails is not asked for again until `online` changes.
asked: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// The running requests.
loading: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// Whether `asked` is about the server. Else only about the disk.
online: bool = false,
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

/// The small round picture before the name of a user of the shown room, for lines of text.
pub fn mark(c: *ui.Context, sys: design.System, user_id: Text, name: Text, side: f32) void {
    if (!sys.chat.avatars) return;
    const box = ui.div(c).size(side, side).rounded(side / 2).bg(sys.tokens.surface_high).center().clip();
    defer box.end();
    ui.access.hide(c, box.index);
    const letter = @import("../Workspace.zig").initial(name);
    if (sys.pictures) |all| all.view(c, box, user_id, letter, side, side / 2, @round(side * 0.5)) else ui.text(c, letter, .{ .size = @round(side * 0.5), .weight = .bold });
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

/// The picture of a user for a notification, where nothing draws it. Loads it if it may.
pub fn fetch(self: *Avatars, url: Text) union(enum) { none, loading, ready: ImageCache.Entry } {
    const uri = matrix.MxcUri.parse(url) catch return .none;
    var buffer: [512]u8 = undefined;
    const key = std.fmt.bufPrint(&buffer, "avatar:{s}", .{uri.bytes}) catch return .none;
    if (self.cache.entries.get(key)) |entry| return if (entry.bytes.len > 0) .{ .ready = entry } else .none;
    if (self.load) self.request(uri, key);
    return if (self.loading.count() > 0) .loading else .none;
}

/// A custom emoji or a sticker, whole, as large as fits into `w` and `h`. False while there is no
/// picture to draw. `seen` is whether it is in view, and only then it loads.
pub fn emote(self: *Avatars, c: *ui.Context, url: Text, w: f32, h: f32, seen: bool) bool {
    const entry = self.emoteEntry(c, url, seen) orelse return false;
    const pw: f32 = @floatFromInt(entry.width);
    const ph: f32 = @floatFromInt(entry.height);
    const scale = @min(w / pw, h / ph);
    return ui.image(c, .{
        .key = c.print("emote:{s}", .{url}),
        .source = .{ .pixels = .{ .bgra = entry.bytes, .width = entry.width, .height = entry.height } },
        .box = .{ .w = @max(1, @round(pw * scale)), .h = @max(1, @round(ph * scale)) },
    });
}

/// The picture of a custom emoji once it is loaded. Null too if it cannot be shown.
pub fn emoteEntry(self: *Avatars, c: *ui.Context, url: Text, seen: bool) ?ImageCache.Entry {
    const uri = matrix.MxcUri.parse(url) catch return null;
    const key = c.print("emote:{s}", .{uri.bytes});
    if (self.cache.entries.get(key)) |entry| {
        if (seen) _ = self.cache.get(key);
        return if (entry.bytes.len > 0 and entry.width > 0 and entry.height > 0) entry else null;
    }
    if (seen and self.load) self.request(uri, key);
    return null;
}

fn request(self: *Avatars, uri: matrix.MxcUri, key: Text) void {
    const worker = self.worker orelse return;
    const online = worker.ready and !worker.offline;
    // What is not on the disk, or failed with the connection, may load once the server answers.
    if (online != self.online) self.asked.clearRetainingCapacity();
    self.online = online;
    if (!online and !worker.loaded) return;
    // Other transfers wait in the same queue, and what is scrolled away need not load.
    if (self.loading.count() >= @as(usize, if (online) max_loading else max_loading_local)) return;
    const seen = self.asked.getOrPut(gpa, std.hash.Wyhash.hash(0, key)) catch return;
    if (seen.found_existing) return;
    const id = worker.submit(.{
        .fetch_thumbnail = .{
            .content = .{ .msgtype = .image, .body = "", .source = .{ .plain = uri } },
            .width = pixels,
            .height = pixels,
            // Only a user has a picture that may lose its edges.
            .method = if (std.mem.startsWith(u8, key, "avatar:")) .crop else .scale,
            .still = pixels,
            .local = !online,
        },
    }) orelse return;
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
    // The same file can be both, and be shown in full by a message.
    const key = std.fmt.bufPrint(&buffer, "{s}:{s}", .{ if (action.request.fetch_thumbnail.method == .crop) "avatar" else "emote", action.request.fetch_thumbnail.content.source.plain.bytes }) catch return true;
    // Evicted later, it may load again.
    _ = self.asked.remove(std.hash.Wyhash.hash(0, key));
    if (broken or !self.cache.putPixels(key, outcome.still.bgra, outcome.still.width, outcome.still.height)) self.cache.putBroken(key);
    return true;
}
