//! The text of a message, with its Markdown shown and links that open in the app or in the browser.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Markdown = @import("../client/Markdown.zig");
const DeepLink = @import("../client/DeepLink.zig");
const Highlight = @import("Highlight.zig");
const Segment = @import("../client/Spoilers.zig").Segment;
const Block = Markdown.Block;
const Text = []const u8;

pub const Style = struct { size: f32, color: ?ui.Color = null };

/// A text is shown as written if it is longer than `Markdown.max_shown`, as it is parsed in every
/// frame, and also with more pieces than any person writes.
const max_pieces = 400;

/// The spoilers that show their text, by the hash of their message and their place in it.
pub const Revealed = std.AutoHashMapUnmanaged(u64, void);

/// Of a message with hidden parts. Without `revealed` they stay hidden.
pub const Spoilers = struct { segments: []const Segment = &.{}, message: Text = "", revealed: ?*Revealed = null };

/// Tests put another function here.
pub var open_url: *const fn (Text) bool = &nanoui.shell.openUrl;

/// The text of a message as the chat settings ask, which the reader can select. `gap` is between blocks.
pub fn selectable(c: *ui.Context, sys: design.System, body: Text, style: Style, gap: f32) void {
    const box = ui.div(c).column().wFull().gap(gap);
    defer box.end();
    c.node(box.index).style.selectable = true;
    if (sys.chat.markdown) view(c, sys, body, style) else ui.text(c, body, .{ .size = style.size, .color = style.color, .wrap = true });
}

/// The text of a message by `name`, which a line like "* Alice waves" (`m.emote`) starts with.
pub fn message(c: *ui.Context, sys: design.System, m: struct { body: Text, name: Text, msgtype: ?Text, literal: bool, rich: []const Block = &.{}, spoilers: Spoilers = .{} }, style: Style, gap: f32) void {
    var chosen = sys;
    chosen.chat.markdown = sys.chat.markdown and !m.literal;
    if (!std.mem.eql(u8, m.msgtype orelse "", "m.emote")) return parts(c, chosen, m.body, m.rich, m.spoilers, style, gap);
    // Apart from the body, as a name must not become Markdown.
    const row = ui.div(c).row().wFull().gap(5);
    defer row.end();
    const who = ui.div(c).maxW(240);
    ui.text(c, c.print("* {s}", .{design.clip(m.name)}), .{ .size = style.size, .color = style.color, .weight = .semibold, .truncate = .ellipsis });
    who.end();
    const words = ui.div(c).column().grow().minW(0);
    defer words.end();
    parts(c, chosen, m.body, m.rich, m.spoilers, style, gap);
}

fn parts(c: *ui.Context, sys: design.System, body: Text, formatted: []const Block, spoilers: Spoilers, style: Style, gap: f32) void {
    if (formatted.len > 0 and sys.chat.markdown and piecesOf(formatted) <= max_pieces) {
        const box = ui.div(c).column().wFull().gap(gap);
        defer box.end();
        c.node(box.index).style.selectable = true;
        return draw(c, sys, formatted, .{ .size = style.size, .color = style.color, .wrap = true });
    }
    if (spoilers.segments.len == 0) return selectable(c, sys, body, style, gap);
    const box = ui.div(c).column().wFull();
    defer box.end();
    c.node(box.index).style.selectable = true;
    // Never the body, which has the hidden text too.
    withSpoilers(c, sys, spoilers, style) catch ui.text(c, sys.t("This message cannot be shown."), .{ .size = style.size, .color = style.color });
}

fn withSpoilers(c: *ui.Context, sys: design.System, spoilers: Spoilers, style: Style) error{OutOfMemory}!void {
    const a = c.alloc();
    var text: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(ui.Span) = .empty;
    var keys: std.ArrayList(u64) = .empty;
    for (spoilers.segments) |segment| {
        const why = segment.spoiler orelse {
            // Of someone, except where `Spoilers` says that it cannot show the message.
            try text.appendSlice(a, if (spoilers.segments.len == 1) sys.tr(segment.text) else segment.text);
            continue;
        };
        const key = std.hash.Wyhash.hash(keys.items.len, spoilers.message);
        try keys.append(a, key);
        const is_shown = if (spoilers.revealed) |revealed| revealed.contains(key) else false;
        const start = text.items.len;
        if (is_shown) {
            try text.appendSlice(a, segment.text);
        } else if (why.len == 0) {
            try text.appendSlice(a, sys.t("\u{a0}Spoiler\u{a0}"));
        } else try text.appendSlice(a, sys.fmt(c, "\u{a0}Spoiler: {s}\u{a0}", .{design.clip(why)}));
        try spans.append(a, .{
            .start = @intCast(start),
            .end = @intCast(text.items.len),
            .weight = if (is_shown) null else .medium,
            .color = if (is_shown) null else sys.theme.background,
            .background = if (is_shown) sys.tokens.surface_highest else sys.theme.text,
            // Each another one, as NanoUI joins neighbors with the same link.
            .link = if (spoilers.revealed == null) null else try std.fmt.allocPrint(a, "{s} spoiler {d}", .{ if (is_shown) sys.t("Hide") else sys.t("Show"), keys.items.len }),
        });
    }
    const clicked = ui.richTextInteractive(c, text.items, spans.items, .{ .size = style.size, .color = style.color, .wrap = true }, .{ .tooltip = .{} }).clicked orelse return;
    const revealed = spoilers.revealed.?;
    if (!revealed.remove(keys.items[clicked])) try revealed.put(std.heap.c_allocator, keys.items[clicked], {});
    c.changed = true;
}

/// Ctrl+C where no text field takes it.
pub fn copyShortcut(c: *ui.Context) void {
    const text = c.selection.text.items;
    if (text.len > 0 and !c.focus_is_text and c.shortcut(.{ .key = 'c', .cmd = true })) c.clipboard.write(c.clipboard.ctx, text);
}

fn view(c: *ui.Context, sys: design.System, body: Text, style: Style) void {
    const plain: ui.TextStyle = .{ .size = style.size, .color = style.color, .wrap = true };
    if (body.len > Markdown.max_shown) return ui.text(c, body, plain);
    const blocks = (Markdown.parse(c.alloc(), body) catch return ui.text(c, body, plain)).blocks;
    if (piecesOf(blocks) > max_pieces) return ui.text(c, body, plain);
    draw(c, sys, blocks, plain);
}

fn piecesOf(blocks: []const Block) usize {
    var pieces = blocks.len;
    for (blocks) |block| pieces += block.runs.len;
    return pieces;
}

fn draw(c: *ui.Context, sys: design.System, blocks: []const Block, plain: ui.TextStyle) void {
    for (blocks, 0..) |block, index| {
        ui.key(c, c.print("block:{d}", .{index}));
        switch (block.kind) {
            .text => rich(c, sys, block, plain),
            .heading => |level| {
                var bigger = plain;
                bigger.size *= switch (level) {
                    1 => 1.5,
                    2 => 1.3,
                    else => 1.1,
                };
                bigger.weight = .bold;
                rich(c, sys, block, bigger);
            },
            .quote => {
                const row = ui.div(c).row().wFull().gap(8).itemsStretch();
                ui.div(c).w(3).rounded(2).bg(sys.tokens.outline_variant).end();
                const column = ui.div(c).column().grow();
                var quiet = plain;
                quiet.color = sys.tokens.on_surface_variant;
                rich(c, sys, block, quiet);
                column.end();
                row.end();
            },
            .code => |language| {
                const box = ui.div(c).wFull().px(10).py(8).rounded(design.radii.sm).bg(sys.tokens.surface_lowest).border(sys.tokens.outline_variant).borderW(1);
                code(c, sys, language, block.text, .{ .size = plain.size, .color = plain.color, .mono = true, .wrap = true });
                box.end();
            },
            .math => |tex| {
                ui.key(c, "math");
                const box = ui.div(c).wFull().px(10).py(8).rounded(design.radii.sm).bg(sys.tokens.surface_low);
                var bigger = plain;
                bigger.size *= 1.2;
                bigger.family = math_fonts;
                bigger.text_align = .center;
                bigger.leading = 1.3;
                ui.text(c, block.text, bigger);
                box.end();
                // The source is what a screen reader can spell out.
                ui.access.describe(c, box.index, .{ .role = .group, .label = sys.fmt(c, "Formula: {s}", .{tex}) });
            },
        }
    }
}

/// The first of these that is there has a sign for nearly everything in a formula.
const math_fonts = "STIX Two Math, STIX Two Text, Cambria Math, Latin Modern Math, Noto Sans Math, DejaVu Serif, serif";

fn code(c: *ui.Context, sys: design.System, language: Text, text: Text, style: ui.TextStyle) void {
    const tokens = Highlight.tokens(c.alloc(), language, text) catch return ui.text(c, text, style);
    const spans = c.alloc().alloc(ui.Span, tokens.len) catch return ui.text(c, text, style);
    const tk = sys.tokens;
    for (tokens, spans) |token, *span| {
        const color = switch (token.kind) {
            .comment => tk.on_surface_variant,
            .string => tk.success,
            .number => tk.warning,
            .keyword => tk.info,
            .function => tk.info.mix(tk.success, 0.5),
            .removed => tk.@"error",
        };
        span.* = .{
            .start = @intCast(token.start),
            .end = @intCast(token.end),
            .italic = token.kind == .comment,
            // Dark enough on the light theme.
            .color = if (sys.theme.dark or token.kind == .comment) color else color.mix(sys.theme.text, 0.2),
        };
    }
    ui.richText(c, text, spans, style);
}

/// A text of custom emojis alone shows them larger.
const large = 2;

/// The text of a block with room for its custom emojis, whose pictures go over it. NanoUI has none in
/// a text. One that is not loaded shows its name.
fn withEmotes(c: *ui.Context, sys: design.System, block: Block, wanted: ui.TextStyle) error{OutOfMemory}!void {
    const a = c.alloc();
    var style = wanted;
    const box = ui.div(c).column().wFull();
    defer box.end();
    // As of the last frame. A row that was not in it asks for another one.
    const old = c.rects.get(c.node(box.index).id);
    if (old == null) c.frameIn(0);
    const seen = if (old) |r| r.y < c.size.h and r.y + r.h > 0 else false;

    var text: std.ArrayList(u8) = .empty;
    var runs: std.ArrayList(Markdown.Run) = .empty;
    var pictures: std.ArrayList(struct { url: Text, name: Text, start: usize }) = .empty;
    var at: usize = 0;
    var alone = true;
    for (block.runs) |run| {
        try text.appendSlice(a, block.text[at..run.start]);
        if (std.mem.trim(u8, block.text[at..run.start], " \n").len > 0 or run.object != .emote) alone = false;
        at = run.end;
        var next = run;
        next.start = text.items.len;
        const name = block.text[run.start..run.end];
        const loaded = if (run.object == .emote) if (sys.pictures) |from| from.emoteEntry(c, run.object.emote, seen) != null else false else false;
        // Blanks that no line breaks between.
        try text.appendSlice(a, if (loaded) "\u{a0}\u{a0}\u{a0}\u{a0}\u{a0}\u{a0}" else name);
        next.end = text.items.len;
        if (loaded) {
            next.url = name;
            next.look = .{};
            try pictures.append(a, .{ .url = run.object.emote, .name = name, .start = next.start });
            // Or two of the same would be one link.
            try text.appendSlice(a, "\u{200a}");
        }
        try runs.append(a, next);
    }
    try text.appendSlice(a, block.text[at..]);
    if (std.mem.trim(u8, block.text[at..], " \n").len > 0) alone = false;
    if (alone) style.size *= large;

    const index: u32 = @intCast(c.nodes.items.len);
    styled(c, sys, .{ .kind = block.kind, .text = text.items, .runs = runs.items }, style);
    if (old == null) return;
    const from = sys.pictures orelse return;
    for (c.node(index).content.text.links) |link| {
        const picture = for (pictures.items) |picture| {
            if (picture.start == link.start) break picture;
        } else continue;
        const id = c.node(link.node).id;
        // Nothing opens, so the keyboard goes past.
        if (std.mem.findScalar(u64, c.focusable_ids.items, id)) |stop| _ = c.focusable_ids.orderedRemove(stop);
        for (c.a11y_items.items) |*item| if (item.id == id) {
            item.role = .image;
            item.label = picture.name;
        };
        const place = c.rects.get(id) orelse {
            c.frameIn(0);
            continue;
        };
        const h = @min(place.h * 1.1, style.size * 1.6);
        ui.key(c, c.print("emote:{d}", .{link.start}));
        const over = ui.div(c).absolute().offset(place.x - old.?.x, place.y - old.?.y + (place.h - h) / 2).size(place.w, h).center();
        _ = from.emote(c, picture.url, place.w, h, seen);
        over.end();
    }
}

fn rich(c: *ui.Context, sys: design.System, block: Block, style: ui.TextStyle) void {
    for (block.runs) |run| if (run.object == .emote) return withEmotes(c, sys, block, style) catch ui.text(c, block.text, style);
    styled(c, sys, block, style);
}

fn styled(c: *ui.Context, sys: design.System, block: Block, style: ui.TextStyle) void {
    if (block.runs.len == 0) return ui.text(c, block.text, style);
    const list = c.alloc().alloc(ui.Span, block.runs.len) catch return ui.text(c, block.text, style);
    // Dark enough on the light theme.
    const link_color = if (sys.theme.dark) sys.tokens.info else sys.tokens.info.mix(sys.theme.text, 0.2);
    for (block.runs, list) |run, *span| span.* = .{
        .start = @intCast(run.start),
        .end = @intCast(run.end),
        .weight = if (run.look.bold) .bold else null,
        .italic = run.look.italic,
        .strike = run.look.strike,
        .mono = run.look.code,
        .background = if (run.look.code) sys.tokens.surface_highest else null,
        .underline = run.url != null and run.object != .emote,
        .color = if (run.url != null) link_color else null,
        .family = if (run.object == .math) math_fonts else null,
        .link = run.url,
    };
    if (ui.richTextInteractive(c, block.text, list, style, .{ .tooltip = .{} }).clicked) |index| if (block.runs[index].object != .emote) follow(c, sys, block.runs[index].url.?);
}

/// Opens a link that was clicked, in the app if it leads to somewhere in Matrix.
pub fn follow(c: *ui.Context, sys: design.System, url: Text) void {
    if (DeepLink.isLink(url)) if (sys.matrix_links) |links| {
        links.hold(url);
        c.changed = true;
        return;
    };
    _ = open_url(url);
}
