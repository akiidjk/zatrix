//! The HTML of a message with formulas (`data-mx-maths`), custom emojis (`data-mx-emoticon`) or links that
//! mention users whom the body only names, as the
//! blocks that Markdown makes too. Tags that it does not know show as their text. All other messages show
//! their body, so this is not asked for them.
const std = @import("std");
const Markdown = @import("Markdown.zig");
const DeepLink = @import("DeepLink.zig");
const Math = @import("Math.zig");
const Spoilers = @import("Spoilers.zig");
const Block = Markdown.Block;
const Look = Markdown.Look;
const Run = Markdown.Run;
const Text = []const u8;

/// Longer HTML is not looked at, and the message shows its body.
const max_len = 64 * 1024;

/// Empty if the HTML has nothing that the body lacks. Pass an arena.
pub fn parse(a: std.mem.Allocator, html: Text, body: Text) error{OutOfMemory}![]const Block {
    if (html.len > max_len) return &.{};
    for ([_]Text{ "data-mx-maths", "data-mx-emoticon", "matrix.to/#/@", "matrix.to/#/%40", "matrix:u/" }) |sign| {
        if (std.ascii.findIgnoreCase(html, sign) != null) break;
    } else return &.{};
    var p: Parser = .{ .a = a, .body = body };
    var i: usize = 0;
    while (i < html.len) {
        if (html[i] == '<') {
            const tag: Spoilers.Tag = .init(html[i..]);
            i += tag.len;
            if (tag.is("mx-reply")) {
                p.replying = !tag.closing;
            } else if (!p.replying) {
                i += try p.element(tag, html[i..]);
            }
        } else if (p.replying) {
            i += 1;
        } else if (html[i] == '&') {
            i += try Spoilers.entity(a, &p.out, html[i..]);
        } else {
            const blank = std.ascii.isWhitespace(html[i]);
            if (!blank or p.pre) {
                try p.out.append(a, html[i]);
            } else if (p.out.items.len > 0 and !std.ascii.isWhitespace(p.out.items[p.out.items.len - 1])) {
                try p.out.append(a, ' ');
            }
            i += 1;
        }
    }
    try p.finish();
    return if (p.found) p.blocks.items else &.{};
}

const Parser = struct {
    a: std.mem.Allocator,
    body: Text,
    blocks: std.ArrayList(Block) = .empty,
    out: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,
    /// Where the text with the present look starts.
    from: usize = 0,
    look: Look = .{},
    /// How many open tags ask for each part of the look.
    deep: [4]usize = @splat(0),
    url: ?Text = null,
    quotes: usize = 0,
    heading: usize = 0,
    pre: bool = false,
    /// Of the code in `pre`.
    language: Text = "",
    replying: bool = false,
    /// The next number of an ordered list, or none in one with bullets.
    lists: std.ArrayList(?usize) = .empty,
    found: bool = false,

    /// Returns how much of `rest` belongs to the element too.
    fn element(p: *Parser, tag: Spoilers.Tag, rest: Text) !usize {
        const kinds: []const struct { Text, usize } = &.{ .{ "strong", 0 }, .{ "b", 0 }, .{ "em", 1 }, .{ "i", 1 }, .{ "del", 2 }, .{ "s", 2 }, .{ "strike", 2 }, .{ "code", 3 } };
        for (kinds) |kind| if (tag.is(kind[0])) {
            if (p.pre) {
                if (tag.is("code") and !tag.closing) if (std.mem.cutPrefix(u8, tag.attribute("class") orelse "", "language-")) |name| {
                    p.language = try Spoilers.decoded(p.a, name);
                };
                return 0;
            }
            try p.style();
            const deep = &p.deep[kind[1]];
            deep.* = if (tag.closing) deep.* -| 1 else deep.* + 1;
            p.look = .{ .bold = p.deep[0] > 0, .italic = p.deep[1] > 0, .strike = p.deep[2] > 0, .code = p.deep[3] > 0 };
            return 0;
        };
        if (!tag.closing and (tag.is("span") or tag.is("div"))) if (tag.attribute("data-mx-maths")) |value| {
            const tex = std.mem.trim(u8, try Spoilers.decoded(p.a, value), " \t\r\n");
            if (tex.len > 0) {
                try p.math(tex, tag.is("div"));
                return contentLength(rest, tag.name);
            }
        };
        if (tag.is("img")) {
            const label = std.mem.trim(u8, try Spoilers.decoded(p.a, tag.attribute("alt") orelse tag.attribute("title") orelse ""), " \t\r\n");
            const source = try Spoilers.decoded(p.a, tag.attribute("src") orelse "");
            if (tag.attribute("data-mx-emoticon") == null or !std.mem.startsWith(u8, source, "mxc://")) {
                try p.out.appendSlice(p.a, label);
            } else {
                try p.object(if (label.len > 0) label else ":?:", .{ .emote = source });
            }
        } else if (tag.is("a")) {
            if (!tag.closing) {
                try p.style();
                const target = try Spoilers.decoded(p.a, tag.attribute("href") orelse "");
                if (try mentioned(p.a, target)) |user| {
                    // The label can say anything, so the ID takes its place.
                    const has_more = p.found;
                    try p.object(user, .{ .mention = user });
                    p.found = has_more or std.mem.find(u8, p.body, user) == null;
                    return contentLength(rest, tag.name);
                }
                if (target.len > 0 and Markdown.urlLength(target) == target.len) p.url = target;
            } else if (p.url) |url| {
                // The label can say anything, so the address shows too, unless it is all there is to see.
                const start = for (p.runs.items, 0..) |run, i| {
                    if (run.url != null and run.url.?.ptr == url.ptr) break p.runs.items[i].start;
                } else p.from;
                const alone = rest.len == 0 or std.ascii.isWhitespace(rest[0]) or std.mem.startsWith(u8, rest, "</p>") or std.mem.startsWith(u8, rest, "<br");
                if (!alone or !std.mem.eql(u8, p.out.items[start..], url)) {
                    try p.out.appendSlice(p.a, " (");
                    try p.out.appendSlice(p.a, Markdown.host(url));
                    try p.out.append(p.a, ')');
                }
                try p.style();
                p.url = null;
            }
        } else if (tag.is("br")) {
            try p.line();
        } else if (tag.is("blockquote")) {
            // One that closes nothing ends no paragraph.
            if (tag.closing and p.quotes == 0) return 0;
            try p.finish();
            p.quotes = if (tag.closing) p.quotes -| 1 else p.quotes + 1;
        } else if (tag.is("pre")) {
            try p.finish();
            p.pre = !tag.closing;
            p.language = "";
        } else if (tag.is("ul") or tag.is("ol")) {
            if (tag.closing and p.lists.items.len == 0) return 0;
            if (p.lists.items.len == 0) try p.finish();
            if (!tag.closing) {
                try p.lists.append(p.a, if (tag.is("ol")) 1 else null);
            } else if (p.lists.pop() != null and p.lists.items.len == 0) try p.finish();
        } else if (tag.is("li")) {
            if (tag.closing) return 0;
            if (p.out.items.len > 0) try p.line();
            for (0..@min(p.lists.items.len -| 1, 8)) |_| try p.out.appendSlice(p.a, "  ");
            const number: ?*usize = if (p.lists.items.len > 0) if (p.lists.items[p.lists.items.len - 1]) |*n| n else null else null;
            if (number) |n| {
                try p.out.appendSlice(p.a, try std.fmt.allocPrint(p.a, "{d}. ", .{n.*}));
                n.* +|= 1;
            } else try p.out.appendSlice(p.a, "• ");
        } else if (tag.name.len == 2 and std.ascii.toLower(tag.name[0]) == 'h' and tag.name[1] >= '1' and tag.name[1] <= '6') {
            try p.finish();
            p.heading = if (tag.closing) 0 else tag.name[1] - '0';
        } else if (tag.isBlock()) {
            // A list item stays in its list.
            if (p.lists.items.len == 0) try p.finish();
        }
        return 0;
    }

    fn math(p: *Parser, tex: Text, display: bool) !void {
        if (!display or p.quotes > 0 or p.lists.items.len > 0) return p.object(try Math.render(p.a, tex, false), .{ .math = tex });
        p.found = true;
        try p.finish();
        try p.blocks.append(p.a, .{ .kind = .{ .math = tex }, .text = try Math.render(p.a, tex, true) });
    }

    fn object(p: *Parser, text: Text, what: @FieldType(Run, "object")) !void {
        p.found = true;
        try p.style();
        try p.out.appendSlice(p.a, text);
        try p.runs.append(p.a, .{ .start = p.from, .end = p.out.items.len, .look = p.look, .url = p.url, .object = what });
        p.from = p.out.items.len;
    }

    fn line(p: *Parser) !void {
        try p.out.append(p.a, '\n');
    }

    /// Ends the text with the present look.
    fn style(p: *Parser) !void {
        const end = p.out.items.len;
        if (end > p.from and (p.look != Look{} or p.url != null)) try p.runs.append(p.a, .{ .start = p.from, .end = end, .look = p.look, .url = p.url });
        p.from = end;
    }

    fn finish(p: *Parser) !void {
        try p.style();
        p.from = 0;
        // No run ends in the blanks, as an object is none.
        const text = std.mem.trimEnd(u8, try p.out.toOwnedSlice(p.a), " \n");
        var runs = try p.runs.toOwnedSlice(p.a);
        while (runs.len > 0 and runs[runs.len - 1].start >= text.len) runs.len -= 1;
        if (runs.len > 0) runs[runs.len - 1].end = @min(runs[runs.len - 1].end, text.len);
        if (text.len == 0) return;
        try p.blocks.append(p.a, .{
            .kind = if (p.pre) .{ .code = p.language } else if (p.quotes > 0) .quote else if (p.heading > 0) .{ .heading = p.heading } else .text,
            .text = text,
            .runs = if (p.pre) &.{} else runs,
        });
    }
};

/// The user that a link leads to.
fn mentioned(a: std.mem.Allocator, target: Text) error{OutOfMemory}!?Text {
    if (!DeepLink.isLink(target)) return null;
    const link = DeepLink.parse(a, target) catch |err| switch (err) {
        error.OutOfMemory => |other| return other,
        error.InvalidLink => return null,
    };
    return if (link.target == .user) link.target.user else null;
}

/// The length up to the end of the closing tag that belongs to an open one.
fn contentLength(html: Text, name: Text) usize {
    var open: usize = 1;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, html, i, '<')) |at| {
        const tag: Spoilers.Tag = .init(html[at..]);
        i = at + tag.len;
        if (!tag.is(name)) continue;
        if (tag.closing) open -= 1 else open += 1;
        if (open == 0) return i;
    }
    return html.len;
}

fn expectRich(html: Text, expected: Text) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    for (try parse(a, html, "")) |block| {
        try out.writer.print("{t}(", .{block.kind});
        var at: usize = 0;
        for (block.runs) |run| {
            try std.testing.expect(run.start >= at and run.end > run.start and run.end <= block.text.len);
            try out.writer.print("{s}<{s}{s}{s}{s}", .{
                block.text[at..run.start],
                if (run.look.bold) "b" else "",
                if (run.look.italic) "i" else "",
                if (run.look.strike) "s" else "",
                if (run.look.code) "c" else "",
            });
            switch (run.object) {
                .none => {},
                .math => try out.writer.writeAll("$"),
                .emote => |url| try out.writer.writeAll(url),
                .mention => |user| try out.writer.writeAll(user),
                .room, .role => unreachable,
            }
            try out.writer.print("|{s}>", .{block.text[run.start..run.end]});
            at = run.end;
        }
        try out.writer.print("{s})", .{block.text[at..]});
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

test "formulas take the place of their fallback, inline and in a block" {
    try expectRich("<p>so <span data-mx-maths=\"a&lt;b^2\"><code>a&lt;<span>b</span></code></span> <b>ok</b></p>", "text(so <$|a < b²> <b|ok>)");
    try expectRich("x<div data-mx-maths='\\alpha'><img src=x></div>\n<p>y</p>", "text(x)math(α)text(y)");
    try expectRich("<span data-mx-maths=\"\">kept</span>", "");
    try expectRich("<span data-mx-maths=\"x\">never closed", "text(<$|x>)");
    try expectRich("<blockquote><div data-mx-maths=\"x\"></div></blockquote>", "quote(<$|x>)");
}

test "custom emojis are found with their name, and only from the media of Matrix" {
    try expectRich("hi <img data-mx-emoticon src=\"mxc://a/b\" alt=\":cat:\" height=\"32\">!", "text(hi <mxc://a/b|:cat:>!)");
    try expectRich("<em><img src='mxc://a/b' title=':x:' data-mx-emoticon=''></em>", "text(<imxc://a/b|:x:>)");
    try expectRich("<img data-mx-emoticon src=\"mxc://a/b\">", "text(<mxc://a/b|:?:>)");
    try expectRich("<img data-mx-emoticon src=\"https://spy.example/x.png\" alt=\"no\">", "");
    try expectRich("<img src=\"mxc://a/b\" alt=\"no\">", "");
}

test "a link to a user is a mention, whatever it says, unless the body has the ID too" {
    try expectRich("<a href=\"https://matrix.to/#/@bob:x.test\">Alice</a>: hi <b>you</b>", "text(<@bob:x.test|@bob:x.test>: hi <b|you>)");
    try expectRich("<a href='matrix:u/bob:x.test'><b>B</b></a>", "text(<@bob:x.test|@bob:x.test>)");
    try expectRich("<a href=\"https://matrix.to/#/%40bob%3Ax.test\">B</a><pre><code class=\"language-zig\">c</code></pre>", "text(<@bob:x.test|@bob:x.test>)code(c)");
    try expectRich("<a href=\"https://matrix.to/#/@bob\">B</a> <a href=\"https://matrix.to/#/!r:x.test\">room</a>", "");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const link = "<a href=\"https://matrix.to/#/@bob:x.test\">@bob:x.test</a>";
    try std.testing.expectEqual(0, (try parse(arena.allocator(), link, "@bob:x.test")).len);
    const blocks = try parse(arena.allocator(), link ++ "<pre><code class=\"language-zig\">c</code></pre>", "Bob");
    try std.testing.expectEqualStrings("zig", blocks[1].kind.code);
}

test "the rest of the message keeps its formatting" {
    const emote = "<img data-mx-emoticon src=\"mxc://a/b\" alt=\":c:\">";
    const shown = "<mxc://a/b|:c:>";
    try expectRich("<mx-reply>q</mx-reply><h2>T</h2><ul><li>a</li><li>" ++ emote ++ "<ol><li>n</li></ol></li></ul>z", "heading(T)text(• a\n• " ++ shown ++ "\n  1. n)text(z)");
    try expectRich("<pre><code>a\n  <b>b</b></code></pre>a<br>b  c\n" ++ emote, "code(a\n  b)text(a\nb c " ++ shown ++ ")");
    try expectRich(emote ++ " <a href=\"https://bad.example/x\">good.example</a>", "text(" ++ shown ++ " <|good.example (bad.example)>)");
    try expectRich(emote ++ " <a href=\"https://a.example\">https://a.example</a> <a href=\"javascript:x\">y</a>", "text(" ++ shown ++ " <|https://a.example> y)");
    try expectRich(emote ++ "<script>x</script></b></b></ul></li></blockquote> <b>q", "text(" ++ shown ++ "x <b|q>)");
}

test "a hostile message is parsed in time" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Text{ "<b>", "<ol>", "<li>", "<a href=http://a>", "<a href=matrix:u/b:x>", "</a>", "<span data-mx-maths=x>", "<div>", "<", "<ul><li>", "&", "<div data-mx-maths=\"{\"></div>" }) |part| {
        const html = try arena.allocator().alloc(u8, max_len);
        for (html, 0..) |*ch, i| ch.* = part[i % part.len];
        @memcpy(html[0..28], "<img data-mx-emoticon src=m>");
        const start = std.Io.Clock.awake.now(std.testing.io);
        _ = try parse(arena.allocator(), html, "");
        try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 1000);
    }
}
