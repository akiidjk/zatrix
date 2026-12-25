//! The text of a message, with its Markdown shown and links that open in the browser.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Markdown = @import("../client/Markdown.zig");
const Highlight = @import("Highlight.zig");
const Block = Markdown.Block;
const Text = []const u8;

pub const Style = struct { size: f32, color: ?ui.Color = null };

/// A text is shown as written if it is longer than `Markdown.max_shown`, as it is parsed in every
/// frame, and also with more pieces than any person writes.
const max_pieces = 400;

/// Tests put another function here.
pub var open_url: *const fn (Text) bool = &nanoui.shell.openUrl;

/// The text of a message as the chat settings ask, which the reader can select. `gap` is between blocks.
pub fn selectable(c: *ui.Context, sys: design.System, body: Text, style: Style, gap: f32) void {
    const box = ui.div(c).column().wFull().gap(gap);
    defer box.end();
    c.node(box.index).style.selectable = true;
    if (sys.chat.markdown) view(c, sys, body, style) else ui.text(c, body, .{ .size = style.size, .color = style.color, .wrap = true });
}

/// The selected text is part of a message, so it is wiped and not only forgotten.
pub fn clearSelection(c: *ui.Context) void {
    c.selection.clear();
    std.crypto.secureZero(u8, c.selection.text.allocatedSlice());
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
    var has_link = false;
    // Dark enough on the light theme.
    const link_color = if (sys.theme.dark) sys.tokens.info else sys.tokens.info.mix(sys.theme.text, 0.2);
    for (block.runs, spans) |run, *span| {
        span.* = .{
            .start = @intCast(run.start),
            .end = @intCast(run.end),
            .weight = if (run.look.bold) .bold else null,
            .italic = run.look.italic,
            .strike = run.look.strike,
            .mono = run.look.code,
            .background = if (run.look.code) sys.tokens.surface_highest else null,
            .underline = run.url != null,
            .color = if (run.url != null) link_color else null,
        };
        if (run.url != null) has_link = true;
    }
    if (!has_link) return ui.richText(c, block.text, spans, style);

    const wrap = ui.div(c).column().wFull();
    defer wrap.end();
    ui.richText(c, block.text, spans, style);
    // Where the links are follows from the width, which is known from the frame before.
    const window = c.state(struct { w: f32 = 0 }, "window");
    if (window.w != c.size.w) c.frameIn(0);
    window.w = c.size.w;
    const width = (c.rects.get(wrap.id()) orelse return c.frameIn(0)).w;
    const height = c.text.lineHeight(style);
    for (c.text.wrapAttributed(block.text, style, spans, width), 0..) |line, row| {
        for (block.runs, 0..) |run, index| {
            const url = run.url orelse continue;
            const start = @max(run.start, line.start);
            const end = @min(run.end, line.end);
            if (start >= end) continue;
            const x = offset(c, block, spans, style, line.start, start);
            const w = offset(c, block, spans, style, start, end);
            ui.key(c, c.print("link:{d}:{d}", .{ index, row }));
            const link = ui.div(c).absolute().offset(x, height * @as(f32, @floatFromInt(row))).size(w, height).tooltip(url, .{});
            const it = c.interact(link.index, .{ .focusable = true });
            ui.access.describe(c, link.index, .{ .role = .link, .label = if (std.mem.eql(u8, url, block.text[run.start..run.end])) url else c.print("{s}, {s}", .{ block.text[run.start..run.end], url }) });
            link.end();
            if (it.clicked) _ = open_url(url);
        }
    }
}

/// The width of a part of a line, whose runs have different fonts.
fn offset(c: *ui.Context, block: Block, spans: []const ui.Span, style: ui.TextStyle, from: usize, to: usize) f32 {
    var x: f32 = 0;
    var at = from;
    for (spans) |span| {
        if (span.end <= at) continue;
        if (span.start >= to) break;
        if (span.start > at) {
            x += c.text.width(block.text[at..span.start], style);
            at = span.start;
        }
        var own = style;
        if (span.weight) |weight| own.weight = weight;
        if (span.italic) own.italic = true;
        if (span.mono) {
            // As NanoUI draws code within a text.
            own.mono = true;
            own.family = null;
            own.size *= style.mono_scale;
        }
        const end = @min(span.end, to);
        x += c.text.width(block.text[at..end], own);
        at = end;
    }
    return x + c.text.width(block.text[at..to], style);
}
