//! Cards below a message for the pages it links to. They are kept only in memory.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const LinkPreview = @import("../client/LinkPreview.zig");
const ImageCache = @import("ImageCache.zig");
const MessageText = @import("MessageText.zig");
const LinkPreviews = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

const max_pages = 256;
const picture_side = 640;
const picture_box: ui.Size = .{ .w = 360, .h = 200 };
const thumbnail_side = 72;

const Page = union(enum) {
    loading,
    /// The server has nothing, or failed. It is not asked again in this session.
    none,
    /// The action that brought it owns the text.
    shown: Inbox.Action,
};

/// By the hash of the address asked for.
pages: std.AutoHashMapUnmanaged(u64, Page) = .empty,
pictures: ImageCache = .{ .cap_entries = 128 },
/// The one running request. Transfers that the user waits for share the same few places.
running: ?struct { id: u64, key: u64 } = null,
asked_pictures: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// Set for the frame, like the rest. Null in a preview.
worker: ?*Inbox.Worker = null,
enabled: bool = true,
/// Also in encrypted rooms, whose links the homeserver does not know otherwise.
encrypted: bool = false,
load_pictures: bool = true,

pub fn deinit(self: *LinkPreviews) void {
    self.forget();
    self.pages.deinit(gpa);
    self.asked_pictures.deinit(gpa);
    self.pictures.deinit();
    self.* = .{};
}

fn forget(self: *LinkPreviews) void {
    var values = self.pages.valueIterator();
    while (values.next()) |page| if (page.* == .shown) page.shown.deinit();
    self.pages.clearRetainingCapacity();
}

/// Draws into the open column of the message.
pub fn view(self: *LinkPreviews, c: *ui.Context, sys: design.System, m: Inbox.Message, room_encrypted: bool) void {
    if (!self.enabled or m.redacted or m.media != null or m.segments.len > 0 or m.event_id == null) return;
    if ((room_encrypted or m.encrypted) and !self.encrypted) return;
    const urls = LinkPreview.links(c.alloc(), m.body) catch return;
    if (urls.len == 0) return;
    // As of the last frame. Messages around the view are drawn too, and only what is seen may load.
    const rect = c.rects.get(c.nodes.items[c.stack.items[c.stack.items.len - 1]].id);
    if (rect == null) c.frameIn(0);
    const seen = if (rect) |r| r.y < c.size.h and r.y + r.h > 0 else false;
    for (urls) |url| {
        const asked = LinkPreview.address(url).?;
        const key = std.hash.Wyhash.hash(0, asked);
        if (self.pages.getPtr(key)) |page| {
            if (page.* == .shown) self.card(c, sys, url, page.shown.outcome.?.link_preview.?, seen);
        } else if (seen) self.request(asked, key);
    }
}

fn ready(self: *LinkPreviews) ?*Inbox.Worker {
    const worker = self.worker orelse return null;
    return if (worker.offline or !worker.ready or self.running != null) null else worker;
}

fn request(self: *LinkPreviews, asked: Text, key: u64) void {
    const worker = self.ready() orelse return;
    if (self.pages.count() >= max_pages) self.forget();
    self.pages.put(gpa, key, .loading) catch return;
    const id = worker.submit(.{ .link_preview = .{ .url = asked } }) orelse {
        _ = self.pages.remove(key);
        return;
    };
    self.running = .{ .id = id, .key = key };
}

fn card(self: *LinkPreviews, c: *ui.Context, sys: design.System, url: Text, page: LinkPreview.Preview, seen: bool) void {
    const tk = sys.tokens;
    ui.key(c, c.print("preview:{s}", .{url}));
    const box = ui.div(c).row().maxW(432).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip().itemsStretch();
    defer box.end();
    ui.div(c).w(4).bg(tk.outline).end();
    const inside = ui.div(c).row().grow().p(12).gap(12);
    defer inside.end();
    const picture = if (page.image) |uri| self.find(uri, seen) else null;
    // Wide ones go below the text, as in the message itself.
    const wide = if (picture) |entry| entry.width * 3 > entry.height * 4 and entry.width >= 200 else false;
    {
        const column = ui.div(c).column().grow().gap(4);
        defer column.end();
        // A page can claim any name, so its host stays visible.
        const host = LinkPreview.host(url);
        const site = if (page.site) |site| (if (std.ascii.eqlIgnoreCase(site, host)) host else c.print("{s} · {s}", .{ site, host })) else host;
        ui.text(c, site, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
        if (page.title) |title| {
            const link = ui.div(c).rounded(sys.radius_sm).control();
            defer link.end();
            ui.access.describe(c, link.index, .{ .role = .link, .label = title });
            const hit = c.interact(link.index, .{ .focusable = true });
            const color = if (sys.theme.dark) tk.info else tk.info.mix(sys.theme.text, 0.2);
            ui.text(c, title, .{ .size = sys.size(.message), .weight = .semibold, .color = if (hit.hovered) sys.theme.text else color, .wrap = true, .max_lines = 2 });
            if (hit.clicked) MessageText.follow(c, sys, url);
        }
        if (page.description) |description| ui.text(c, description, .{ .size = sys.size(.label), .wrap = true, .max_lines = 4 });
        if (wide) draw(c, sys, page.image.?.bytes, picture.?, true);
    }
    if (picture) |entry| if (!wide) draw(c, sys, page.image.?.bytes, entry, false);
}

fn draw(c: *ui.Context, sys: design.System, uri: Text, entry: ImageCache.Entry, wide: bool) void {
    const size: ui.Size = .{ .w = @floatFromInt(entry.width), .h = @floatFromInt(entry.height) };
    _ = ui.image(c, .{
        .key = c.print("preview:{s}", .{uri}),
        .source = .{ .pixels = .{ .bgra = entry.bytes, .width = entry.width, .height = entry.height } },
        .box = if (wide) ImageCache.fittedBox(entry.width, entry.height, picture_box.w, picture_box.h) else .{ .w = thumbnail_side, .h = thumbnail_side },
        .radius = sys.radius_sm,
        .part = if (wide) .{ 0, 0, 1, 1 } else ImageCache.middle(size),
    });
}

fn find(self: *LinkPreviews, uri: matrix.MxcUri, seen: bool) ?ImageCache.Entry {
    if (self.pictures.entries.get(uri.bytes)) |entry| {
        if (seen) _ = self.pictures.get(uri.bytes);
        return if (entry.bytes.len > 0) entry else null;
    }
    if (!seen or !self.load_pictures) return null;
    const worker = self.ready() orelse return null;
    const key = std.hash.Wyhash.hash(0, uri.bytes);
    const asked = self.asked_pictures.getOrPut(gpa, key) catch return null;
    if (asked.found_existing) return null;
    const id = worker.submit(.{ .fetch_thumbnail = .{
        .content = .{ .msgtype = .image, .body = "", .source = .{ .plain = uri } },
        .width = picture_side,
        .height = picture_side,
        .still = picture_side,
    } }) orelse return null;
    self.running = .{ .id = id, .key = key };
    return null;
}

/// Takes the answer to a request of this. False for any other action, which the caller keeps.
pub fn complete(self: *LinkPreviews, action: *Inbox.Action) bool {
    const running = self.running orelse return false;
    if (running.id != action.id) return false;
    self.running = null;
    const outcome = action.outcome.?;
    // What failed with the connection may load once it is back.
    const lost = outcome == .failed and (outcome.failed.kind == .offline or outcome.failed.kind == .canceled);
    if (action.request == .link_preview) {
        // Gone if the pages were forgotten meanwhile.
        if (self.pages.getPtr(running.key)) |page| {
            if (lost) {
                _ = self.pages.remove(running.key);
            } else if (outcome == .link_preview and outcome.link_preview != null) {
                page.* = .{ .shown = action.* };
                return true;
            } else page.* = .none;
        }
    } else {
        const uri = action.request.fetch_thumbnail.content.source.plain.bytes;
        if (outcome == .still) {
            _ = self.pictures.putPixels(uri, outcome.still.bgra, outcome.still.width, outcome.still.height);
            // Evicted later, it may load again.
            _ = self.asked_pictures.remove(running.key);
        } else if (lost) _ = self.asked_pictures.remove(running.key);
    }
    action.deinit();
    return true;
}
