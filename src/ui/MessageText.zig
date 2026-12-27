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
pub fn message(c: *ui.Context, sys: design.System, m: struct { body: Text, name: Text, msgtype: ?Text, literal: bool, spoilers: Spoilers = .{} }, style: Style, gap: f32) void {
    var chosen = sys;
    chosen.chat.markdown = sys.chat.markdown and !m.literal;
    if (!std.mem.eql(u8, m.msgtype orelse "", "m.emote")) return parts(c, chosen, m.body, m.spoilers, style, gap);
    // Apart from the body, as a name must not become Markdown.
    const row = ui.div(c).row().wFull().gap(5);
    defer row.end();
    const who = ui.div(c).maxW(240);
    ui.text(c, c.print("* {s}", .{design.clip(m.name)}), .{ .size = style.size, .color = style.color, .weight = .semibold, .truncate = .ellipsis });
    who.end();
    const words = ui.div(c).column().grow().minW(0);
    defer words.end();
    parts(c, chosen, m.body, m.spoilers, style, gap);
}

fn parts(c: *ui.Context, sys: design.System, body: Text, spoilers: Spoilers, style: Style, gap: f32) void {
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
    var pieces = blocks.len;
    for (blocks) |block| pieces += block.runs.len;
    if (pieces > max_pieces) return ui.text(c, body, plain);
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
                code(c, sys, language, block.text, .{ .size = style.size, .color = style.color, .mono = true, .wrap = true });
                box.end();
            },
        }
    }
}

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

fn rich(c: *ui.Context, sys: design.System, block: Block, style: ui.TextStyle) void {
    if (block.runs.len == 0) return ui.text(c, block.text, style);
    const spans = c.alloc().alloc(ui.Span, block.runs.len) catch return ui.text(c, block.text, style);
    // Dark enough on the light theme.
    const link_color = if (sys.theme.dark) sys.tokens.info else sys.tokens.info.mix(sys.theme.text, 0.2);
    for (block.runs, spans) |run, *span| span.* = .{
        .start = @intCast(run.start),
        .end = @intCast(run.end),
        .weight = if (run.look.bold) .bold else null,
        .italic = run.look.italic,
        .strike = run.look.strike,
        .mono = run.look.code,
        .background = if (run.look.code) sys.tokens.surface_highest else null,
        .underline = run.url != null,
        .color = if (run.url != null) link_color else null,
        .link = run.url,
    };
    if (ui.richTextInteractive(c, block.text, spans, style, .{ .tooltip = .{} }).clicked) |index| follow(c, sys, block.runs[index].url.?);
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
