//! The text of a message: basic Markdown and links that open in the browser. What it does not
//! understand stays as written.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Text = []const u8;

pub const Style = struct { size: f32, color: ?ui.Color = null };

/// Longer texts are shown as written, as they are parsed in every frame.
const max_parsed = 16 * 1024;
/// The same for one with more pieces than any person writes.
const max_pieces = 400;

/// Tests put another function here.
pub var open_url: *const fn (Text) bool = &nanoui.shell.openUrl;

pub fn view(c: *ui.Context, sys: design.System, body: Text, style: Style) void {
    const plain: ui.TextStyle = .{ .size = style.size, .color = style.color, .wrap = true };
    if (body.len > max_parsed) return ui.text(c, body, plain);
    const blocks = parse(c.alloc(), body) catch return ui.text(c, body, plain);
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
            .code => {
                const box = ui.div(c).wFull().px(10).py(8).rounded(design.radii.sm).bg(sys.tokens.surface_lowest).border(sys.tokens.outline_variant).borderW(1);
                ui.text(c, block.text, .{ .size = style.size, .color = style.color, .mono = true, .wrap = true });
                box.end();
            },
        }
    }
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

const Look = packed struct { bold: bool = false, italic: bool = false, strike: bool = false, code: bool = false };
const Run = struct { start: usize, end: usize, look: Look, url: ?Text = null };
const Block = struct {
    kind: union(enum) { text, heading: usize, quote, code },
    /// Without markers.
    text: Text,
    /// In order and apart from each other. Text between them has no style.
    runs: []const Run = &.{},
};

fn parse(a: std.mem.Allocator, body: Text) ![]const Block {
    var p: Parser = .{ .a = a };
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (!p.endless_fence and fence(line)) if (closingFence(lines.rest())) |code_len| {
            try p.finish();
            const code = lines.rest()[0..code_len];
            try p.blocks.append(a, .{ .kind = .code, .text = std.mem.trimEnd(u8, code, "\r\n") });
            lines.index = lines.index.? + code_len;
            // The line of the closing fence.
            _ = lines.next();
            continue;
        } else {
            p.endless_fence = true;
        };
        if (headingLevel(line)) |level| {
            try p.finish();
            try p.inlineText(std.mem.trim(u8, line[level..], " \r"), .{});
            try p.finishAs(.{ .heading = level });
            continue;
        }
        const quoted = std.mem.startsWith(u8, line, "> ") or std.mem.eql(u8, line, ">");
        if (p.open and quoted != p.quoting) try p.finish();
        if (p.open) try p.out.append(a, '\n');
        p.open = true;
        p.quoting = quoted;
        var rest = if (quoted) line[@min(2, line.len)..] else line;
        const indent = rest.len - std.mem.trimStart(u8, rest, " ").len;
        for ([_]Text{ "- ", "* ", "+ " }) |bullet| if (std.mem.startsWith(u8, rest[indent..], bullet)) {
            try p.out.appendSlice(a, rest[0..indent]);
            try p.out.appendSlice(a, "• ");
            rest = rest[indent + bullet.len ..];
            break;
        };
        try p.inlineText(rest, .{});
    }
    try p.finish();
    return p.blocks.items;
}

fn fence(line: Text) bool {
    const rest = std.mem.trim(u8, line, " \r");
    // The rest of the line can name a language, which does not show. More than a word would be lost.
    return std.mem.startsWith(u8, rest, "```") and std.mem.findAny(u8, rest[3..], "` ") == null;
}

/// The length of the code before the closing fence.
fn closingFence(rest: Text) ?usize {
    var at: usize = 0;
    var lines = std.mem.splitScalar(u8, rest, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \r"), "```")) return at;
        at += line.len + 1;
    }
    return null;
}

fn headingLevel(line: Text) ?usize {
    const level = std.mem.findNone(u8, line, "#") orelse return null;
    return if (level >= 1 and level <= 6 and line[level] == ' ' and std.mem.trim(u8, line[level..], " \r").len > 0) level else null;
}

const Parser = struct {
    a: std.mem.Allocator,
    blocks: std.ArrayList(Block) = .empty,
    out: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,
    open: bool = false,
    quoting: bool = false,
    /// No fence closes any more, so none is looked for again.
    endless_fence: bool = false,
    /// What `inlineText` got, also while it is in a part of it.
    line: Text = "",

    fn finish(p: *Parser) !void {
        if (p.open) try p.finishAs(if (p.quoting) .quote else .text);
    }

    fn finishAs(p: *Parser, kind: @FieldType(Block, "kind")) !void {
        try p.blocks.append(p.a, .{ .kind = kind, .text = try p.out.toOwnedSlice(p.a), .runs = try p.runs.toOwnedSlice(p.a) });
        p.open = false;
    }

    fn emit(p: *Parser, text: Text, look: Look, url: ?Text) !void {
        if (text.len == 0) return;
        const start = p.out.items.len;
        try p.out.appendSlice(p.a, text);
        if (look == Look{} and url == null) return;
        try p.runs.append(p.a, .{ .start = start, .end = p.out.items.len, .look = look, .url = url });
    }

    /// Each level sets another part of `look`, so it nests at most three deep.
    fn inlineText(p: *Parser, s: Text, look: Look) error{OutOfMemory}!void {
        if (look == Look{}) p.line = s;
        // A marker without an end has none for later ones either, so a long line is not searched
        // again and again.
        var endless: [6]bool = @splat(false);
        var plain: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const ch = s[i];
            if (ch == '\\' and i + 1 < s.len and std.mem.findScalar(u8, "\\`*_~[", s[i + 1]) != null) {
                try p.emit(s[plain..i], look, null);
                plain = i + 1;
                i += 2;
                continue;
            }
            if (ch == '`' and !endless[0]) {
                if (std.mem.findScalarPos(u8, s, i + 1, '`')) |end| if (end > i + 1) {
                    try p.emit(s[plain..i], look, null);
                    var code = look;
                    code.code = true;
                    try p.emit(s[i + 1 .. end], code, null);
                    i = end + 1;
                    plain = i;
                    continue;
                } else {} else endless[0] = true;
            }
            if (ch == '[') {
                const middle = std.mem.findAnyPos(u8, s, i + 1, "[]") orelse s.len;
                if (std.mem.startsWith(u8, s[middle..], "](")) {
                    const url = s[middle + 2 ..][0..urlLength(s[middle + 2 ..])];
                    const end = middle + 2 + url.len;
                    const label = s[i + 1 .. middle];
                    if (url.len > 0 and end < s.len and s[end] == ')' and honest(label)) {
                        try p.emit(s[plain..i], look, null);
                        const apart = startsApart(p.out.items) and endsApart(p.line[@intFromPtr(s.ptr) - @intFromPtr(p.line.ptr) + end + 1 ..]);
                        try p.emit(label, look, url);
                        // A label can look like another address than it opens, also together with
                        // what is next to it.
                        if (!apart or !(onlyWords(label) or names(label, host(url)))) {
                            try p.emit(" (", look, url);
                            try p.emit(host(url), look, url);
                            try p.emit(")", look, url);
                        }
                        i = end + 1;
                        plain = i;
                        continue;
                    }
                }
            }
            if (ch == 'h' and (i == 0 or !std.ascii.isAlphanumeric(s[i - 1]))) {
                const len = urlLength(s[i..]);
                if (len > 0) {
                    try p.emit(s[plain..i], look, null);
                    try p.emit(s[i..][0..len], look, s[i..][0..len]);
                    i += len;
                    plain = i;
                    continue;
                }
            }
            const doubled = i + 1 < s.len and s[i + 1] == ch;
            const marker: ?struct { len: usize, slot: usize, look: Look } = switch (ch) {
                '*', '_' => if (doubled)
                    .{ .len = 2, .slot = if (ch == '*') 1 else 2, .look = .{ .bold = true } }
                else
                    .{ .len = 1, .slot = if (ch == '*') 3 else 4, .look = .{ .italic = true } },
                '~' => if (doubled) .{ .len = 2, .slot = 5, .look = .{ .strike = true } } else null,
                else => null,
            };
            if (marker) |m| {
                const added: u4 = @bitCast(m.look);
                const have: u4 = @bitCast(look);
                if (have & added == 0 and !endless[m.slot] and opens(s, i, m.len)) {
                    if (closes(s, i + m.len, s[i..][0..m.len])) |end| {
                        try p.emit(s[plain..i], look, null);
                        try p.inlineText(s[i + m.len .. end], @bitCast(have | added));
                        i = end + m.len;
                        plain = i;
                        continue;
                    }
                    endless[m.slot] = true;
                }
                i += m.len;
                continue;
            }
            i += 1;
        }
        try p.emit(s[plain..], look, null);
    }
};

fn wordBefore(s: Text, at: usize, marker: u8) bool {
    return at > 0 and isWord(s[at - 1], marker);
}

fn wordAfter(s: Text, at: usize, marker: u8) bool {
    return at < s.len and isWord(s[at], marker);
}

/// Scripts without spaces between words use only `*`, so there other letters do not count.
fn isWord(ch: u8, marker: u8) bool {
    return std.ascii.isAlphanumeric(ch) or (marker == '_' and ch >= 0x80);
}

/// A word_with_underscores, 2 * 3 and 2*3*4 stay as they are.
fn opens(s: Text, at: usize, len: usize) bool {
    if (at + len >= s.len or s[at + len] == ' ') return false;
    return !wordBefore(s, at, s[at]);
}

fn closes(s: Text, from: usize, marker: Text) ?usize {
    var at = from + 1;
    while (std.mem.findPos(u8, s, at, marker)) |end| {
        const after = end + marker.len;
        const run = after < s.len and s[after] == marker[0];
        if (marker.len == 1 and run) {
            // A pair belongs to bold inside.
            at = after + 1;
            continue;
        }
        if (s[end - 1] != ' ' and !wordAfter(s, after, marker[0])) return if (run and marker.len == 2) end + 1 else end;
        at = after;
    }
    return null;
}

/// The length of the web address that `s` starts with, without the punctuation of the sentence.
fn urlLength(s: Text) usize {
    const scheme: usize = if (std.mem.startsWith(u8, s, "https://")) 8 else if (std.mem.startsWith(u8, s, "http://")) 7 else return 0;
    if (scheme == s.len or !(std.ascii.isAlphanumeric(s[scheme]) or s[scheme] >= 0x80)) return 0;
    var end = scheme;
    var depth: usize = 0;
    while (end < s.len) : (end += 1) switch (s[end]) {
        0...' ', '<', '>', '"', '`', '[', ']', 0x7f => break,
        '(' => depth += 1,
        ')' => if (depth == 0) break else {
            depth -= 1;
        },
        0xe2, 0xef => if (hidden(s[end..])) break,
        else => {},
    };
    trim: while (end > scheme) {
        if (std.mem.findScalar(u8, ".,;:!?'*_~", s[end - 1]) != null) {
            end -= 1;
            continue;
        }
        for ([_]Text{ "。", "，", "、", "！", "？", "）", "」", "»", "”", "’", "…" }) |mark| if (std.mem.endsWith(u8, s[scheme..end], mark)) {
            end -= mark.len;
            continue :trim;
        };
        break;
    }
    return if (end == scheme) 0 else end;
}

/// Whether a character starts here that shows nothing or turns the direction of the text, U+200B to
/// U+200F, U+202A to U+202E, U+2060 to U+206F and U+FEFF.
fn hidden(s: Text) bool {
    if (s.len < 3) return false;
    return switch (std.mem.readInt(u24, s[0..3], .big)) {
        0xe2808b...0xe2808f, 0xe280aa...0xe280ae, 0xe281a0...0xe281af, 0xefbbbf => true,
        else => false,
    };
}

/// Whether a label can stand for a link: it shows something, hides nothing and is no address.
fn honest(label: Text) bool {
    if (std.mem.trim(u8, label, " \t\r").len == 0 or std.mem.find(u8, label, ":/") != null) return false;
    for (0..label.len) |i| if (hidden(label[i..])) return false;
    return true;
}

/// The host of a web address, without a user name, which could pose as one.
fn host(url: Text) Text {
    const rest = url[std.mem.find(u8, url, "//").? + 2 ..];
    const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#\\") orelse rest.len];
    return authority[if (std.mem.findScalarLast(u8, authority, '@')) |at| at + 1 else 0..];
}

/// Whether a label is ordinary words, which no one takes for an address. Punctuation beyond ASCII can
/// look like a dot or a slash, or like nothing.
fn onlyWords(label: Text) bool {
    for (label, 0..) |ch, i| switch (ch) {
        '/', '\\', '@', '(', 0xc2, 0xe2, 0xef => return false,
        0xe3 => if (std.mem.startsWith(u8, label[i + 1 ..], "\x80") or std.mem.startsWith(u8, label[i + 1 ..], "\x85\xa4")) return false,
        '.', ':' => if (i + 1 < label.len and label[i + 1] != ' ') return false,
        else => {},
    };
    return true;
}

/// Whether the label is an address at this host, without the scheme.
fn names(label: Text, target: Text) bool {
    if (std.mem.findAny(u8, label, " \t\r") != null) return false;
    const shown = label[0 .. std.mem.findAny(u8, label, "/?#") orelse label.len];
    return std.ascii.eqlIgnoreCase(withoutWww(shown), withoutWww(target));
}

fn withoutWww(name: Text) Text {
    return if (std.ascii.startsWithIgnoreCase(name, "www.")) name[4..] else name;
}

fn startsApart(before: Text) bool {
    return before.len == 0 or std.mem.findScalar(u8, " \t\r\n([{\"'", before[before.len - 1]) != null;
}

fn endsApart(after: Text) bool {
    const blanks = " \t\r\n";
    const rest = after[std.mem.findNone(u8, after, "*_~") orelse after.len ..];
    // Text in parentheses could pose as the host that is shown there, also behind what shows nothing.
    for (rest) |ch| switch (ch) {
        '(' => return false,
        'a'...'z', 'A'...'Z', '0'...'9', 0xc3...0xe1, 0xe4...0xee, 0xf0...0xff => break,
        else => {},
    };
    if (rest.len == 0 or std.mem.findScalar(u8, blanks, rest[0]) != null) return true;
    if (std.mem.findScalar(u8, ".:,;", rest[0]) != null) return rest.len == 1 or std.mem.findScalar(u8, blanks, rest[1]) != null;
    return std.mem.findScalar(u8, ")]}!?\"'", rest[0]) != null;
}

fn expectBlocks(body: Text, expected: Text) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    for (try parse(a, body)) |block| {
        try out.writer.print("{t}(", .{block.kind});
        var at: usize = 0;
        for (block.runs) |run| {
            try std.testing.expect(run.start >= at and run.end > run.start);
            try out.writer.writeAll(block.text[at..run.start]);
            try out.writer.print("<{s}{s}{s}{s}{s}{s}:{s}>", .{
                if (run.look.bold) "b" else "", if (run.look.italic) "i" else "", if (run.look.strike) "s" else "",
                if (run.look.code) "c" else "", if (run.url != null) "@" else "", run.url orelse "",
                block.text[run.start..run.end],
            });
            at = run.end;
        }
        try out.writer.print("{s})", .{block.text[at..]});
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

test "emphasis nests, and what is no Markdown stays as written" {
    try expectBlocks("a **b** *c* _d_ ~~e~~ `f*g*`", "text(a <b:b> <i:c> <i:d> <s:e> <c:f*g*>)");
    try expectBlocks("**a *b* c** ***d***", "text(<b:a ><bi:b><b: c> <bi:d>)");
    for ([_]Text{ "2 * 3 * 4", "snake_case_name __init", "2*3*4", "имя_файла_тут é_x_é", "f(*args, **kw) g(*args, **kw)", "``` two words\n```", "C:\\dir\\#x", "**open", "a ~ b ~~ c", "`", "``", "* ", "line\n\n  two ", "", "[a](b)", "****" }) |plain| {
        var buf: [64]u8 = undefined;
        const shown = if (std.mem.eql(u8, plain, "* ")) "• " else plain;
        try expectBlocks(plain, try std.fmt.bufPrint(&buf, "text({s})", .{shown}));
    }
    try expectBlocks("\\*a\\* \\\\", "text(*a* \\)");
}

test "headings, quotes, bullets and code are blocks" {
    try expectBlocks("# A *b*\ntext\n#tag\n> q\n> r\n- one\n  * two", "heading(A <i:b>)text(text\n#tag)quote(q\nr)text(• one\n  • two)");
    try expectBlocks("x\n```zig\na *b*\n\n  c\n```\ny", "text(x)code(a *b*\n\n  c)text(y)");
    try expectBlocks("```\nopen", "text(```\nopen)");
    try expectBlocks("```\n```", "code()");
}

test "web addresses are links without the punctuation around them" {
    try expectBlocks("See https://a.example/x_y_z?q=1, ok", "text(See <@https://a.example/x_y_z?q=1:https://a.example/x_y_z?q=1>, ok)");
    try expectBlocks("(http://a.example/b_(c)).", "text((<@http://a.example/b_(c):http://a.example/b_(c)>).)");
    try expectBlocks("**[site](https://a.example)**", "text(<b@https://a.example:site>)");
    try expectBlocks("*see https://a.example/a*b c*", "text(<i:see ><i@https://a.example/a*b:https://a.example/a*b><i: c>)");
    try expectBlocks("«https://a.example/x»。 https://a.example/\u{202e}gpj", "text(«<@https://a.example/x:https://a.example/x>»。 <@https://a.example/:https://a.example/>\u{202e}gpj)");
    // A label that looks like another address shows the real one too.
    try expectBlocks("[www.good.example](https://bad.example/x)", "text(<@https://bad.example/x:www.good.example><@https://bad.example/x: (><@https://bad.example/x:bad.example><@https://bad.example/x:)>)");
    try expectBlocks("[a.example/x](https://www.a.example/y)", "text(<@https://www.a.example/y:a.example/x>)");
    for ([_][2]Text{
        .{ "[", "good.example/login" },
        .{ "https:[", "//good.example/login" },
        .{ "[", "/good.example" },
        .{ "[", "https\u{2236}//good.example" },
        .{ "[", "good\u{2024}example" },
        .{ "[", "\u{2800}" },
        .{ "[", "\u{3164}" },
        .{ "good[", "\u{ff0e}example" },
        .{ "good[", "example" },
    }) |case| {
        var buf: [2][256]u8 = undefined;
        const url = "https://bad.example";
        try expectBlocks(
            try std.fmt.bufPrint(&buf[0], "{s}{s}]({s})", .{ case[0], case[1], url }),
            try std.fmt.bufPrint(&buf[1], "text({s}<@{s}:{s}><@{s}: (><@{s}:bad.example><@{s}:)>)", .{ case[0][0 .. case[0].len - 1], url, case[1], url, url, url }),
        );
    }
    // Also in pieces.
    try expectBlocks("[good](http://b)[.example](http://b)", "text(<@http://b:good><@http://b: (><@http://b:b><@http://b:)><@http://b:.example><@http://b: (><@http://b:b><@http://b:)>)");
    try expectBlocks("**[good](http://b)**[.example](http://b)", "text(<b@http://b:good><b@http://b: (><b@http://b:b><b@http://b:)><@http://b:.example><@http://b: (><@http://b:b><@http://b:)>)");
    // Also with what follows the emphasis, and with what poses as the host.
    try expectBlocks("**[good](http://b)**.example", "text(<b@http://b:good><b@http://b: (><b@http://b:b><b@http://b:)>.example)");
    try expectBlocks("[in](http://b) (good.example)", "text(<@http://b:in><@http://b: (><@http://b:b><@http://b:)> (good.example))");
    for ([_]Text{ " \u{200b}(good.example)", " \u{a0}(good.example)", " \x01(good.example)" }) |posing| {
        var buf: [2][128]u8 = undefined;
        try expectBlocks(
            try std.fmt.bufPrint(&buf[0], "[in](http://b){s}", .{posing}),
            try std.fmt.bufPrint(&buf[1], "text(<@http://b:in><@http://b: (><@http://b:b><@http://b:)>{s})", .{posing}),
        );
    }
    try expectBlocks("[in](http://b) `(good)`", "text(<@http://b:in><@http://b: (><@http://b:b><@http://b:)> <c:(good)>)");
    try expectBlocks("[in](http://b) [ (b)](http://b)", "text(<@http://b:in><@http://b: (><@http://b:b><@http://b:)> <@http://b: (b)><@http://b: (><@http://b:b><@http://b:)>)");
    try expectBlocks("[in](http://b) or (x)", "text(<@http://b:in> or (x))");
    try expectBlocks("[in](http://b),com", "text(<@http://b:in><@http://b: (><@http://b:b><@http://b:)>,com)");
    try expectBlocks("[b/ good.example](http://b)", "text(<@http://b:b/ good.example><@http://b: (><@http://b:b><@http://b:)>)");
    try expectBlocks("([the docs: part 2.](http://b)), **[имя](http://b)**.", "text((<@http://b:the docs: part 2.>), <b@http://b:имя>.)");
    try expectBlocks("https://пример.рф/x https://。", "text(<@https://пример.рф/x:https://пример.рф/x> https://。)");
    try std.testing.expectEqualStrings("bad.example", host("https://good.example@bad.example/x"));
    for ([_]Text{ "[ ](https", "[https:/\u{200b}/good.example](https" }) |label| {
        const text = try std.mem.concat(std.testing.allocator, u8, &.{ label, "://bad.example)" });
        defer std.testing.allocator.free(text);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "text({s}<@https://bad.example:https://bad.example>))", .{label[0 .. label.len - 5]});
        defer std.testing.allocator.free(expected);
        try expectBlocks(text, expected);
    }
    // Only the web, and no label that hides where it goes.
    for ([_]Text{ "[a](javascript:x)", "file:///etc/passwd", "https://", "xhttps://a.example" }) |plain| {
        var buf: [64]u8 = undefined;
        try expectBlocks(plain, try std.fmt.bufPrint(&buf, "text({s})", .{plain}));
    }
    try expectBlocks("[https://good.example](https://bad.example)", "text([<@https://good.example:https://good.example>](<@https://bad.example:https://bad.example>))");
}

test "a long hostile text is parsed in time" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Text{ "*a ", "_a ", "**a ", "[", "`a", "~~a ", "> ", "```\n", "```a\n", "http://(", "http://a(", "[a](", "\\", "[a](http://a" }) |part| {
        var body: [max_parsed]u8 = undefined;
        for (&body, 0..) |*ch, index| ch.* = part[index % part.len];
        const start = std.Io.Clock.awake.now(std.testing.io);
        _ = try parse(arena.allocator(), &body);
        // What grows with the square of the length takes seconds here.
        try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 500);
    }
}
