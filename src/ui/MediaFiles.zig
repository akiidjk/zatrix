const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const ImageCache = @import("ImageCache.zig");
const PictureViewer = @import("PictureViewer.zig");
const Playback = @import("Playback.zig");
const player_view = @import("MediaPlayer.zig");
const MediaFiles = @This();

/// Preview-only view-model types for `--preview` mode.
pub const MediaItem = struct {
    name: []const u8,
    sender: []const u8,
    size_label: []const u8,
    date_label: []const u8,
    icon_kind: design.Icon,
};

pub const FileItem = struct {
    name: []const u8,
    sender: []const u8,
    size_label: []const u8,
    kind_label: []const u8,
    date_label: []const u8,
};

pub const AssetTab = enum(usize) {
    all = 0,
    images = 1,
    files = 2,
};

pub const Action = union(enum) {
    none,
    back,
    fetch: matrix.media_events.MediaContent,
    save: struct {
        source: matrix.media_events.Source,
        filename: []const u8,
    },
    /// Open the picture in the viewer.
    show: matrix.media_events.MediaContent,
    load_older,
};

/// What is known about media before the listed ones.
pub const Older = enum { none, offered, loading };

active_tab: usize = 0,

pub const sample_media = [_]MediaItem{
    .{ .name = "q4-metrics-overview.png", .sender = "Elena", .size_label = "640 KB", .date_label = "14:11", .icon_kind = .image },
    .{ .name = "workspace-flow.svg", .sender = "Vance", .size_label = "118 KB", .date_label = "11:40", .icon_kind = .image },
    .{ .name = "theme-presets-preview.png", .sender = "Sora", .size_label = "312 KB", .date_label = "Yesterday", .icon_kind = .image },
};

pub const sample_files = [_]FileItem{
    .{ .name = "q4-roadmap-summary.pdf", .sender = "Vance", .size_label = "420 KB", .kind_label = "PDF Document", .date_label = "14:19" },
    .{ .name = "design-tokens-v3.fig", .sender = "Elena", .size_label = "1.8 MB", .kind_label = "Figma File", .date_label = "13:05" },
    .{ .name = "release-notes-draft.md", .sender = "Alex", .size_label = "14 KB", .kind_label = "Markdown", .date_label = "Yesterday" },
};

pub fn formatBytes(buf: *[32]u8, bytes: ?u64) []const u8 {
    const n = bytes orelse return "Unknown size";
    if (n >= 1024 * 1024) {
        const tenths = (n * 10) / (1024 * 1024);
        return std.fmt.bufPrint(buf, "{d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch "MB";
    }
    if (n >= 1024) {
        return std.fmt.bufPrint(buf, "{d} KB", .{@max(@as(u64, 1), n / 1024)}) catch "KB";
    }
    return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "B";
}

/// What a file is as its sender says it, like "PDF". Never read from the name, which has it anyway.
pub fn typeLabel(c: *ui.Context, sys: design.System, content: matrix.media_events.MediaContent) []const u8 {
    const mime = (if (content.info) |info| info.mimetype else null) orelse return sys.t("File");
    const kind = mime[if (std.mem.findScalar(u8, mime, '/')) |at| at + 1 else 0..];
    if (kind.len == 0 or kind.len > 4) return sys.t("File");
    const upper = c.alloc().alloc(u8, kind.len) catch return sys.t("File");
    for (kind, upper) |char, *to| to.* = if (std.ascii.isAlphanumeric(char)) std.ascii.toUpper(char) else return sys.t("File");
    return upper;
}

fn isVisual(msgtype: matrix.media_events.MediaMsgType) bool {
    return msgtype == .image or msgtype == .video;
}

fn kindLabel(content: matrix.media_events.MediaContent) []const u8 {
    if (content.info) |info| if (info.mimetype) |m| return m;
    return switch (content.msgtype) {
        .image => i18n.mark("Image"),
        .video => i18n.mark("Video"),
        .audio => i18n.mark("Audio"),
        .file => i18n.mark("File"),
    };
}

/// The media of the room, newest first, for the side panel and the compact screen.
pub fn viewPanel(
    self: *MediaFiles,
    c: *ui.Context,
    sys: design.System,
    live_messages: []const Inbox.Message,
    older: Older,
    image_cache: ?*ImageCache,
    playback: *Playback,
    members: []const Inbox.RoomMember,
    is_preview: bool,
) Action {
    const tk = sys.tokens;
    var action: Action = .none;
    const col = ui.div(c).column().wFull().gap(12);
    defer col.end();

    _ = design.segmented(c, sys, &.{ sys.t("All"), sys.t("Media"), sys.t("Files") }, &self.active_tab);

    const show_media = self.active_tab == 0 or self.active_tab == 1;
    const show_files = self.active_tab == 0 or self.active_tab == 2;

    if (!is_preview) {
        var media_count: usize = 0;
        var file_count: usize = 0;
        for (live_messages) |m| {
            const media = m.media orelse continue;
            if (isVisual(media.msgtype)) media_count += 1 else file_count += 1;
        }
        if (!(show_media and media_count > 0) and !(show_files and file_count > 0) and older != .loading) {
            ui.text(c, sys.t("No media or files here yet."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
        }
        if (show_media and media_count > 0) {
            ui.text(c, sys.t("Shared media"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
            var newest_first = std.mem.reverseIterator(live_messages);
            while (newest_first.next()) |m| {
                const media = m.media orelse continue;
                if (!isVisual(media.msgtype)) continue;
                // Unlike the index, the position stays when older ones load.
                const at = m.position orelse @as(i64, @intCast(newest_first.index));
                if (media.msgtype == .video and playback.canPlay(m)) {
                    ui.key(c, c.print("lv:{d}", .{at}));
                    const item = ui.div(c).column().wFull();
                    defer item.end();
                    if (playback.view(c, sys, m)) action = .{ .save = .{ .source = media.source, .filename = media.filename orelse media.body } };
                    continue;
                }
                var size_buf: [32]u8 = undefined;
                const size_str = formatBytes(&size_buf, if (media.info) |info| info.size else null);
                var key_buf: [512]u8 = undefined;
                // What the timeline shows, so it is not fetched twice.
                const preview = if (image_cache != null and ImageCache.isSupportedImageContent(media)) image_cache.?.preview(&key_buf, media, sys.chat.pictureBox(), c.scale) else null;
                const cache_key = if (preview) |p| p.key else null;
                const cache: ?*ImageCache = if (cache_key != null and image_cache.?.contains(cache_key.?)) image_cache else null;
                const label = media.filename orelse media.body;
                ui.key(c, c.print("lm:{d}", .{at}));
                const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                if (cache) |ic| {
                    if (ic.sizeOf(c, cache_key.?) != null) {
                        if (thumbnail(c, sys, ic, cache_key.?, 34, label)) action = .{ .show = media };
                    } else {
                        const thumb = ui.div(c).size(34, 34).rounded(sys.radius_sm).bg(tk.surface_high).center();
                        design.icon(c, .image, 15, tk.on_surface_variant);
                        thumb.end();
                    }
                } else {
                    const thumb = ui.div(c).size(34, 34).rounded(sys.radius_sm).bg(tk.surface_high).center();
                    design.icon(c, .image, 15, tk.on_surface_variant);
                    thumb.end();
                }
                const meta = ui.div(c).column().grow().gap(2);
                ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
                const author = design.personName(c, members, m.sender);
                const by = ui.div(c).row().wFull().itemsCenter().gap(5);
                @import("Avatars.zig").mark(c, sys, m.sender, author, 16);
                const words = ui.div(c).row().w(0).grow().minW(0);
                ui.text(c, c.print("{s} · {s} · {s}", .{ author, size_str, sys.chat.clock.time(c, m) }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                words.end();
                by.end();
                meta.end();
                const btns = ui.div(c).row().gap(4);
                if (cache == null and ui.button(c, if (cache_key != null) sys.t("Load preview") else sys.t("Fetch"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                    action = .{ .fetch = media };
                }
                if (ui.button(c, sys.t("Save"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                    action = .{ .save = .{ .source = media.source, .filename = label } };
                }
                btns.end();
                card.end();
            }
        }
        if (show_files and file_count > 0) {
            ui.text(c, sys.t("Shared files"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
            var newest_first = std.mem.reverseIterator(live_messages);
            while (newest_first.next()) |m| {
                const media = m.media orelse continue;
                if (isVisual(media.msgtype)) continue;
                const at = m.position orelse @as(i64, @intCast(newest_first.index));
                if (playback.canPlay(m)) {
                    ui.key(c, c.print("lp:{d}", .{at}));
                    const item = ui.div(c).column().wFull();
                    defer item.end();
                    if (playback.view(c, sys, m)) action = .{ .save = .{ .source = media.source, .filename = media.filename orelse media.body } };
                    continue;
                }
                var size_buf: [32]u8 = undefined;
                const size_str = formatBytes(&size_buf, if (media.info) |info| info.size else null);
                const label = media.filename orelse media.body;
                ui.key(c, c.print("lf:{d}", .{at}));
                const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                const ico = ui.div(c).size(32, 32).rounded(sys.radius_sm).bg(tk.surface_high).center();
                design.icon(c, .file_text, 15, tk.on_surface_variant);
                ico.end();
                const meta = ui.div(c).column().grow().gap(2);
                ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
                ui.text(c, c.print("{s} · {s}", .{ size_str, sys.tr(kindLabel(media)) }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                meta.end();
                const btns = ui.div(c).row().gap(4);
                if (ui.button(c, sys.t("Fetch"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                    action = .{ .fetch = media };
                }
                if (ui.button(c, sys.t("Save"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                    action = .{ .save = .{ .source = media.source, .filename = label } };
                }
                btns.end();
                card.end();
            }
        }
        if (older != .none) {
            ui.key(c, "mf-older");
            if (ui.button(c, if (older == .loading) sys.t("Loading…") else sys.t("Load older"), .{
                .variant = .ghost,
                .width = .fill,
                .size = sys.size(.label),
                .focusable = true,
                .disabled = older == .loading,
            }).clicked) {
                action = .load_older;
            }
        }
        return action;
    }

    if (show_media) {
        ui.text(c, sys.t("Shared media"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
        for (sample_media) |item| {
            ui.key(c, item.name);
            const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const thumb = ui.div(c).size(36, 36).rounded(sys.radius_sm).bg(tk.surface_high).center();
            design.icon(c, item.icon_kind, 16, tk.on_surface_variant);
            thumb.end();
            const meta = ui.div(c).column().grow().gap(2);
            ui.text(c, item.name, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
            ui.text(c, c.print("{s} · {s} · {s}", .{ item.sender, item.size_label, item.date_label }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
            meta.end();
            card.end();
        }
    }

    if (show_files) {
        ui.text(c, sys.t("Shared files"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
        for (sample_files) |file| {
            ui.key(c, file.name);
            const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const ico = ui.div(c).size(32, 32).rounded(sys.radius_sm).bg(tk.surface_high).center();
            design.icon(c, .file_text, 15, tk.on_surface_variant);
            ico.end();
            const meta = ui.div(c).column().grow().gap(2);
            ui.text(c, file.name, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
            ui.text(c, c.print("{s} · {s}", .{ file.size_label, file.kind_label }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
            meta.end();
            card.end();
        }
    }

    ui.text(c, sys.t("Sample files. Sign in to view room media."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
    return action;
}

/// The screen of a compact window, which has no side panel.
pub fn viewFull(
    self: *MediaFiles,
    c: *ui.Context,
    sys: design.System,
    room_title: []const u8,
    live_messages: []const Inbox.Message,
    older: Older,
    image_cache: ?*ImageCache,
    playback: *Playback,
    members: []const Inbox.RoomMember,
    is_preview: bool,
    status_notice: ?[]const u8,
) Action {
    const tk = sys.tokens;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    const compact = c.size.w < design.space.compact_breakpoint;
    const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
    const back = design.backButton(c, sys, "mf-back", compact, sys.t("Back to timeline"));
    design.icon(c, .folder, 16, tk.on_surface_variant);
    ui.text(c, sys.fmt(c, "Media and files in {s}", .{room_title}), .{ .size = sys.size(.message), .weight = .semibold, .truncate = .ellipsis });
    hdr.end();
    design.hLine(c, tk.outline_variant);

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(14).gap(14);
    defer scroll.end();
    if (status_notice) |msg| design.statusChip(c, sys, msg, .info);
    const action = self.viewPanel(c, sys, live_messages, older, image_cache, playback, members, is_preview);
    return if (back) .back else action;
}

/// True if it was clicked.
fn thumbnail(c: *ui.Context, sys: design.System, cache: *ImageCache, key: []const u8, side: f32, label: []const u8) bool {
    const box = PictureViewer.button(c, sys, label);
    _ = cache.thumbnail(c, key, side, sys.radius_sm, player_view.isVisible(c, box.id()));
    box.end();
    return c.interact(box.index, .{ .focusable = true }).clicked;
}
