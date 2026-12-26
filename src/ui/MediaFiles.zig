const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const ImageCache = @import("ImageCache.zig");
const PictureViewer = @import("PictureViewer.zig");
const Playback = @import("Playback.zig");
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
    fetch: struct {
        source: matrix.media_events.Source,
        content_type: ?[]const u8,
        label: []const u8,
    },
    save: struct {
        source: matrix.media_events.Source,
        filename: []const u8,
    },
    /// Open the picture in the viewer.
    show: matrix.media_events.MediaContent,
};

active_tab: usize = 0,

pub const sample_media = [_]MediaItem{
    .{ .name = "q4-metrics-overview.png", .sender = "@elena", .size_label = "640 KB", .date_label = "14:11", .icon_kind = .image },
    .{ .name = "workspace-flow.svg", .sender = "@mvance", .size_label = "118 KB", .date_label = "11:40", .icon_kind = .image },
    .{ .name = "theme-presets-preview.png", .sender = "@sora", .size_label = "312 KB", .date_label = "Yesterday", .icon_kind = .image },
};

pub const sample_files = [_]FileItem{
    .{ .name = "q4-roadmap-summary.pdf", .sender = "@mvance:matrix.org", .size_label = "420 KB", .kind_label = "PDF Document", .date_label = "14:19" },
    .{ .name = "design-tokens-v3.fig", .sender = "@elena:zatrix.dev", .size_label = "1.8 MB", .kind_label = "Figma File", .date_label = "13:05" },
    .{ .name = "release-notes-draft.md", .sender = "@alex:zatrix.dev", .size_label = "14 KB", .kind_label = "Markdown", .date_label = "Yesterday" },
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

fn isVisual(msgtype: matrix.media_events.MediaMsgType) bool {
    return msgtype == .image or msgtype == .video;
}

fn kindLabel(content: matrix.media_events.MediaContent) []const u8 {
    if (content.info) |info| if (info.mimetype) |m| return m;
    return switch (content.msgtype) {
        .image => "Image",
        .video => "Video",
        .audio => "Audio",
        .file => "File",
    };
}

/// Compact contextual side-panel variant.
pub fn viewPanel(
    self: *MediaFiles,
    c: *ui.Context,
    sys: design.System,
    live_messages: []const Inbox.Message,
    image_cache: ?*ImageCache,
    playback: *Playback,
    is_preview: bool,
) Action {
    const tk = sys.tokens;
    var action: Action = .none;
    const col = ui.div(c).column().wFull().gap(12);
    defer col.end();

    _ = ui.segmented(c, &.{ "All", "Media", "Files" }, &self.active_tab);

    const show_media = self.active_tab == 0 or self.active_tab == 1;
    const show_files = self.active_tab == 0 or self.active_tab == 2;

    if (!is_preview) {
        var media_count: usize = 0;
        var file_count: usize = 0;
        for (live_messages) |m| {
            const media = m.media orelse continue;
            if (isVisual(media.msgtype)) media_count += 1 else file_count += 1;
        }
        if (media_count == 0 and file_count == 0) {
            ui.text(c, "No shared media or files cached in this room yet.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
            return action;
        }
        if (show_media and media_count > 0) {
            ui.text(c, "Shared media", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
            for (live_messages, 0..) |m, idx| {
                const media = m.media orelse continue;
                if (!isVisual(media.msgtype)) continue;
                if (media.msgtype == .video and playback.canPlay(m)) {
                    ui.key(c, c.print("lv:{d}", .{idx}));
                    const item = ui.div(c).column().wFull();
                    defer item.end();
                    if (playback.view(c, sys, m)) action = .{ .save = .{ .source = media.source, .filename = media.filename orelse media.body } };
                    continue;
                }
                var size_buf: [32]u8 = undefined;
                const size_str = formatBytes(&size_buf, if (media.info) |info| info.size else null);
                var key_buf: [256]u8 = undefined;
                const cache_key = if (ImageCache.isSupportedImageContent(media)) ImageCache.sourceKey(&key_buf, media.source) else null;
                const cached_bytes = if (image_cache) |ic| if (cache_key) |k| ic.peek(k) else null else null;
                const label = media.filename orelse media.body;
                ui.key(c, c.print("lm:{d}", .{idx}));
                const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                if (cached_bytes) |bytes| {
                    if (ui.imageSize(c, cache_key.?, bytes) != null) {
                        if (thumbnail(c, cache_key.?, bytes, 34, label)) action = .{ .show = media };
                    } else {
                        const thumb = ui.div(c).size(34, 34).rounded(design.radii.sm).bg(tk.surface_high).center();
                        design.icon(c, if (media.source == .encrypted) .lock else .image, 15, if (media.source == .encrypted) tk.success else tk.on_surface_variant);
                        thumb.end();
                    }
                } else {
                    const thumb = ui.div(c).size(34, 34).rounded(design.radii.sm).bg(tk.surface_high).center();
                    design.icon(c, if (media.source == .encrypted) .lock else .image, 15, if (media.source == .encrypted) tk.success else tk.on_surface_variant);
                    thumb.end();
                }
                const meta = ui.div(c).column().grow().gap(2);
                ui.text(c, label, .{ .size = 12, .weight = .medium, .truncate = .ellipsis });
                ui.text(c, c.print("{s} · {s} · {s}", .{ m.sender, size_str, sys.chat.clock.time(c, m) }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                meta.end();
                const btns = ui.div(c).row().gap(4);
                if (ui.button(c, "Fetch", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                    action = .{ .fetch = .{ .source = media.source, .content_type = if (media.info) |info| info.mimetype else null, .label = label } };
                }
                if (ui.button(c, "Save", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                    action = .{ .save = .{ .source = media.source, .filename = label } };
                }
                btns.end();
                card.end();
            }
        }
        if (show_files and file_count > 0) {
            ui.text(c, "Shared files", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
            for (live_messages, 0..) |m, idx| {
                const media = m.media orelse continue;
                if (isVisual(media.msgtype)) continue;
                if (playback.canPlay(m)) {
                    ui.key(c, c.print("lp:{d}", .{idx}));
                    const item = ui.div(c).column().wFull();
                    defer item.end();
                    if (playback.view(c, sys, m)) action = .{ .save = .{ .source = media.source, .filename = media.filename orelse media.body } };
                    continue;
                }
                var size_buf: [32]u8 = undefined;
                const size_str = formatBytes(&size_buf, if (media.info) |info| info.size else null);
                const label = media.filename orelse media.body;
                ui.key(c, c.print("lf:{d}", .{idx}));
                const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                const ico = ui.div(c).size(32, 32).rounded(design.radii.sm).bg(tk.surface_high).center();
                design.icon(c, if (media.source == .encrypted) .lock else .file_text, 15, if (media.source == .encrypted) tk.success else tk.on_surface_variant);
                ico.end();
                const meta = ui.div(c).column().grow().gap(2);
                ui.text(c, label, .{ .size = 12, .weight = .medium, .truncate = .ellipsis });
                ui.text(c, c.print("{s} · {s}", .{ size_str, kindLabel(media) }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                meta.end();
                const btns = ui.div(c).row().gap(4);
                if (ui.button(c, "Fetch", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                    action = .{ .fetch = .{ .source = media.source, .content_type = if (media.info) |info| info.mimetype else null, .label = label } };
                }
                if (ui.button(c, "Save", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                    action = .{ .save = .{ .source = media.source, .filename = label } };
                }
                btns.end();
                card.end();
            }
        }
        return action;
    }

    if (show_media) {
        ui.text(c, "Shared media", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
        for (sample_media) |item| {
            ui.key(c, item.name);
            const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const thumb = ui.div(c).size(36, 36).rounded(design.radii.sm).bg(tk.surface_high).center();
            design.icon(c, item.icon_kind, 16, tk.on_surface_variant);
            thumb.end();
            const meta = ui.div(c).column().grow().gap(2);
            ui.text(c, item.name, .{ .size = 12, .weight = .medium, .truncate = .ellipsis });
            ui.text(c, c.print("{s} · {s} · {s}", .{ item.sender, item.size_label, item.date_label }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            meta.end();
            card.end();
        }
    }

    if (show_files) {
        ui.text(c, "Shared files", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
        for (sample_files) |file| {
            ui.key(c, file.name);
            const card = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const ico = ui.div(c).size(32, 32).rounded(design.radii.sm).bg(tk.surface_high).center();
            design.icon(c, .file_text, 15, tk.on_surface_variant);
            ico.end();
            const meta = ui.div(c).column().grow().gap(2);
            ui.text(c, file.name, .{ .size = 12, .weight = .medium, .truncate = .ellipsis });
            ui.text(c, c.print("{s} · {s}", .{ file.size_label, file.kind_label }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            meta.end();
            card.end();
        }
    }

    ui.text(c, "Sample files. Sign in to view room media.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
    return action;
}

/// Full-pane Stitch Media & Files Browser screen.
pub fn viewFull(
    self: *MediaFiles,
    c: *ui.Context,
    sys: design.System,
    room_title: []const u8,
    live_messages: []const Inbox.Message,
    image_cache: ?*ImageCache,
    playback: *Playback,
    is_preview: bool,
    status_notice: ?[]const u8,
) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    // Header
    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (compact and design.iconButton(c, "mf-back", .chevron_left, false, sys, "Back")) action = .back;
        design.icon(c, .folder, 16, tk.on_surface_variant);
        ui.text(c, c.print("Media & files / {s}", .{room_title}), .{ .size = sys.scaleFont(14), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        if (!compact) {
            if (ui.button(c, "Back to timeline", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) action = .back;
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24).gap(20);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(880).gap(20);
    defer inner.end();

    if (status_notice) |msg| {
        design.statusChip(c, sys, msg, .info);
    }

    if (!is_preview) {
        var media_count: usize = 0;
        var file_count: usize = 0;
        for (live_messages) |m| {
            const media = m.media orelse continue;
            if (isVisual(media.msgtype)) media_count += 1 else file_count += 1;
        }
        {
            const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
            if (design.filterPill(c, "mf-all", c.print("All ({d})", .{media_count + file_count}), self.active_tab == 0, sys)) self.active_tab = 0;
            if (design.filterPill(c, "mf-media", c.print("Images ({d})", .{media_count}), self.active_tab == 1, sys)) self.active_tab = 1;
            if (design.filterPill(c, "mf-files", c.print("Files ({d})", .{file_count}), self.active_tab == 2, sys)) self.active_tab = 2;
            bar.end();
        }
        if (media_count == 0 and file_count == 0) {
            const card = design.sectionCard(c, sys);
            ui.text(c, "No shared media or files yet", .{ .size = sys.scaleFont(14), .weight = .semibold });
            ui.text(c, "Images, videos, audio clips, and files sent in this room will appear here automatically.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
            card.end();
            return action;
        }
        if ((self.active_tab == 0 or self.active_tab == 1) and media_count > 0) {
            ui.text(c, "Shared media", .{ .size = sys.scaleFont(16), .weight = .semibold });
            const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
            var shown: usize = 0;
            for (live_messages, 0..) |m, idx| {
                const media = m.media orelse continue;
                if (!isVisual(media.msgtype)) continue;
                if (shown > 0) design.hLine(c, tk.outline_variant);
                shown += 1;
                if (media.msgtype == .video and playback.canPlay(m)) {
                    ui.key(c, c.print("fv:{d}", .{idx}));
                    const item = ui.div(c).column().wFull().px(14).py(10).gap(6);
                    defer item.end();
                    if (playback.view(c, sys, m)) action = .{ .save = .{ .source = media.source, .filename = media.filename orelse media.body } };
                    ui.text(c, m.sender, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                    continue;
                }
                var size_buf: [32]u8 = undefined;
                const size_str = formatBytes(&size_buf, if (media.info) |info| info.size else null);
                var key_buf: [256]u8 = undefined;
                const cache_key = if (ImageCache.isSupportedImageContent(media)) ImageCache.sourceKey(&key_buf, media.source) else null;
                const cached_bytes = if (image_cache) |ic| if (cache_key) |k| ic.peek(k) else null else null;
                const label = media.filename orelse media.body;
                ui.key(c, c.print("fm:{d}", .{idx}));
                const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12).hover(tk.surface_high);
                if (cached_bytes) |bytes| {
                    if (ui.imageSize(c, cache_key.?, bytes) != null) {
                        if (thumbnail(c, cache_key.?, bytes, 48, label)) action = .{ .show = media };
                    } else {
                        design.icon(c, if (media.source == .encrypted) .lock else .image, 16, if (media.source == .encrypted) tk.success else tk.on_surface_variant);
                    }
                } else {
                    design.icon(c, if (media.source == .encrypted) .lock else .image, 16, if (media.source == .encrypted) tk.success else tk.on_surface_variant);
                }
                const name_col = ui.div(c).column().grow().gap(2);
                ui.text(c, label, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
                ui.text(c, m.sender, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                name_col.end();
                if (media.source == .encrypted) design.statusChip(c, sys, "Encrypted", .success);
                ui.text(c, c.print("{s}", .{size_str}), .{ .size = 12, .color = sys.theme.text });
                const btns = ui.div(c).row().gap(6);
                if (ui.button(c, "Download", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                    action = .{ .fetch = .{ .source = media.source, .content_type = if (media.info) |info| info.mimetype else null, .label = label } };
                }
                if (ui.button(c, "Save as...", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                    action = .{ .save = .{ .source = media.source, .filename = label } };
                }
                btns.end();
                row.end();
            }
            table.end();
        }
        if ((self.active_tab == 0 or self.active_tab == 2) and file_count > 0) {
            ui.text(c, "Shared files", .{ .size = sys.scaleFont(16), .weight = .semibold });
            const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
            if (!compact) {
                const th = ui.div(c).row().wFull().px(14).py(7).itemsCenter().gap(12).bg(tk.surface);
                ui.text(c, "FILENAME", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
                ui.spacer(c);
                ui.text(c, "TYPE · SIZE · ACTIONS", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
                th.end();
                design.hLine(c, tk.outline_variant);
            }
            var shown: usize = 0;
            for (live_messages, 0..) |m, idx| {
                const media = m.media orelse continue;
                if (isVisual(media.msgtype)) continue;
                if (shown > 0) design.hLine(c, tk.outline_variant);
                shown += 1;
                const label = media.filename orelse media.body;
                if (playback.canPlay(m)) {
                    ui.key(c, c.print("fp:{d}", .{idx}));
                    const item = ui.div(c).column().wFull().px(14).py(10).gap(6);
                    defer item.end();
                    if (playback.view(c, sys, m)) action = .{ .save = .{ .source = media.source, .filename = label } };
                    ui.text(c, m.sender, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                    continue;
                }
                var size_buf: [32]u8 = undefined;
                const size_str = formatBytes(&size_buf, if (media.info) |info| info.size else null);
                ui.key(c, c.print("ff:{d}", .{idx}));
                const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12).hover(tk.surface_high);
                design.icon(c, if (media.source == .encrypted) .lock else .file_text, 16, if (media.source == .encrypted) tk.success else tk.on_surface_variant);
                const name_col = ui.div(c).column().grow().gap(2);
                ui.text(c, label, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
                ui.text(c, m.sender, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                name_col.end();
                if (!compact) ui.text(c, kindLabel(media), .{ .size = 12, .color = tk.on_surface_variant });
                if (media.source == .encrypted) design.statusChip(c, sys, "Encrypted", .success);
                ui.text(c, c.print("{s}", .{size_str}), .{ .size = 12, .color = sys.theme.text });
                const btns = ui.div(c).row().gap(6);
                if (ui.button(c, "Download", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                    action = .{ .fetch = .{ .source = media.source, .content_type = if (media.info) |info| info.mimetype else null, .label = label } };
                }
                if (ui.button(c, "Save as...", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                    action = .{ .save = .{ .source = media.source, .filename = label } };
                }
                btns.end();
                row.end();
            }
            table.end();
        }
        return action;
    }

    // Filter tabs (preview mode)
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
        if (design.filterPill(c, "mf-all", "All (6)", self.active_tab == 0, sys)) self.active_tab = 0;
        if (design.filterPill(c, "mf-media", "Images (3)", self.active_tab == 1, sys)) self.active_tab = 1;
        if (design.filterPill(c, "mf-files", "Files (3)", self.active_tab == 2, sys)) self.active_tab = 2;
        bar.end();
    }

    if (self.active_tab == 0 or self.active_tab == 1) {
        ui.text(c, "Shared media", .{ .size = sys.scaleFont(16), .weight = .semibold });
        const grid = if (compact) ui.div(c).column().wFull().gap(10) else ui.div(c).row().wFull().gap(12);
        for (sample_media) |item| {
            ui.key(c, item.name);
            const card = ui.div(c).column().grow().p(12).gap(10).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
            const preview = ui.div(c).wFull().h(88).rounded(design.radii.sm).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
            design.icon(c, item.icon_kind, 26, tk.on_surface_variant);
            preview.end();
            const meta = ui.div(c).column().gap(2);
            ui.text(c, item.name, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
            ui.text(c, c.print("{s} · {s} · {s}", .{ item.sender, item.size_label, item.date_label }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            meta.end();
            card.end();
        }
        grid.end();
    }

    if (self.active_tab == 0 or self.active_tab == 2) {
        ui.text(c, "Shared files", .{ .size = sys.scaleFont(16), .weight = .semibold });
        const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
        if (!compact) {
            const th = ui.div(c).row().wFull().px(14).py(7).itemsCenter().gap(12).bg(tk.surface);
            ui.text(c, "FILENAME", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            ui.spacer(c);
            ui.text(c, "TYPE · SIZE · DATE", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            th.end();
            design.hLine(c, tk.outline_variant);
        }
        for (sample_files, 0..) |file, i| {
            if (i > 0) design.hLine(c, tk.outline_variant);
            ui.key(c, file.name);
            const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12).hover(tk.surface_high);
            design.icon(c, .file_text, 16, tk.on_surface_variant);
            const name_col = ui.div(c).column().grow().gap(2);
            ui.text(c, file.name, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
            ui.text(c, file.sender, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            name_col.end();
            if (!compact) {
                ui.text(c, file.kind_label, .{ .size = 12, .color = tk.on_surface_variant });
            }
            ui.text(c, file.size_label, .{ .size = 12, .color = sys.theme.text });
            ui.text(c, file.date_label, .{ .size = 11, .color = tk.on_surface_variant });
            row.end();
        }
        table.end();
    }

    return action;
}

/// True if it was clicked.
fn thumbnail(c: *ui.Context, key: []const u8, bytes: []const u8, side: f32, label: []const u8) bool {
    const box = PictureViewer.button(c, label);
    _ = ImageCache.thumbnail(c, key, bytes, side, design.radii.sm);
    box.end();
    return box.clicked();
}
