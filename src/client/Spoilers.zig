//! Spoilers (`data-mx-spoiler`) in the HTML of a message. The body of such a message has the hidden
//! text too, so nothing may show the body as long as there are spoilers.
const std = @import("std");
const i18n = @import("../i18n.zig");
const Text = []const u8;

pub const Segment = struct {
    text: Text,
    /// Set for a hidden text. Empty without a reason.
    spoiler: ?Text = null,
};

/// More HTML than this is not looked at, and the message shows as one spoiler.
const max_len = 64 * 1024;

/// The text of the HTML in parts, or nothing if it hides none. Pass an arena.
// ponytail: the text around a spoiler has no formatting. Map the tags to `Markdown.Run` if it needs some.
pub fn parse(a: std.mem.Allocator, html: Text) error{OutOfMemory}![]const Segment {
    if (std.ascii.findIgnoreCase(html, "data-mx-spoiler") == null) return &.{};
    if (html.len > max_len) return a.dupe(Segment, &.{.{ .text = i18n.mark("This message is too long to show."), .spoiler = "" }});
    var parts: std.ArrayList(Segment) = .empty;
    var out: std.ArrayList(u8) = .empty;
    var reason: ?Text = null;
    // Open spans inside the spoiler, with the one that hides it.
    var depth: usize = 0;
    var found = false;
    var quoted = false;
    var i: usize = 0;
    while (i < html.len) {
        if (html[i] == '&') {
            i += try entity(a, &out, html[i..]);
            continue;
        }
        if (html[i] != '<') {
            if (!quoted) try out.append(a, html[i]);
            i += 1;
            continue;
        }
        const tag: Tag = .init(html[i..]);
        i += tag.len;
        if (tag.is("mx-reply")) {
            quoted = !tag.closing;
        } else if (quoted) {} else if (tag.is("span")) {
            if (tag.closing) {
                if (depth == 0) continue;
                depth -= 1;
                if (depth > 0) continue;
                try flush(a, &parts, &out, reason);
                reason = null;
            } else if (depth > 0) {
                depth += 1;
            } else if (tag.attribute("data-mx-spoiler")) |value| {
                try flush(a, &parts, &out, null);
                reason = std.mem.trim(u8, try decoded(a, value), " \t\r\n");
                depth = 1;
                found = true;
            }
        } else if (tag.is("img")) {
            // A custom emoji has only this text.
            if (tag.attribute("alt")) |value| try out.appendSlice(a, try decoded(a, value));
        } else if (tag.is("br") or (tag.closing and tag.isBlock())) {
            try out.append(a, '\n');
        }
    }
    // A span that is never closed hides the rest.
    try flush(a, &parts, &out, reason);
    if (!found) return &.{};
    while (parts.items.len > 0) {
        const last = &parts.items[parts.items.len - 1];
        last.text = std.mem.trimEnd(u8, last.text, "\n");
        if (last.text.len > 0 or last.spoiler != null) break;
        _ = parts.pop();
    }
    return parts.items;
}

fn flush(a: std.mem.Allocator, parts: *std.ArrayList(Segment), out: *std.ArrayList(u8), spoiler: ?Text) !void {
    if (out.items.len == 0 and spoiler == null) return;
    try parts.append(a, .{ .text = try out.toOwnedSlice(a), .spoiler = spoiler });
}

pub const Tag = struct {
    /// With its brackets.
    len: usize,
    closing: bool = false,
    name: Text = "",
    rest: Text = "",

    pub fn init(html: Text) Tag {
        var quote: u8 = 0;
        const end = for (html[1..], 1..) |ch, i| {
            if (quote != 0) {
                if (ch == quote) quote = 0;
            } else if (ch == '"' or ch == '\'') {
                quote = ch;
            } else if (ch == '>') break i;
        } else return .{ .len = html.len };
        const inside = html[1..end];
        const closing = inside.len > 0 and inside[0] == '/';
        const body = inside[@intFromBool(closing)..];
        const name = body[0 .. std.mem.findAny(u8, body, " \t\r\n/") orelse body.len];
        return .{ .len = end + 1, .closing = closing, .name = name, .rest = body[name.len..] };
    }

    pub fn is(self: Tag, name: Text) bool {
        return std.ascii.eqlIgnoreCase(self.name, name);
    }

    pub fn isBlock(self: Tag) bool {
        return for ([_]Text{ "p", "div", "li", "blockquote", "pre", "h1", "h2", "h3", "h4", "h5", "h6", "tr" }) |name| {
            if (self.is(name)) break true;
        } else false;
    }

    /// The raw value, empty for an attribute without one. Null if it is not there.
    pub fn attribute(self: Tag, wanted: Text) ?Text {
        const blanks = " \t\r\n/";
        var rest = self.rest;
        while (true) {
            rest = std.mem.trimStart(u8, rest, blanks);
            if (rest.len == 0) return null;
            const name = rest[0 .. std.mem.findAny(u8, rest, blanks ++ "=") orelse rest.len];
            rest = std.mem.trimStart(u8, rest[name.len..], " \t\r\n");
            var value: Text = "";
            if (rest.len > 0 and rest[0] == '=') {
                rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
                if (rest.len > 0 and (rest[0] == '"' or rest[0] == '\'')) {
                    const end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse rest.len;
                    value = rest[1..end];
                    rest = rest[@min(end + 1, rest.len)..];
                } else {
                    value = rest[0 .. std.mem.findAny(u8, rest, " \t\r\n") orelse rest.len];
                    rest = rest[value.len..];
                }
            }
            if (std.ascii.eqlIgnoreCase(name, wanted)) return value;
        }
    }
};

/// Appends the character that `html` starts with as an entity, or `&` if it is none. Returns its length.
pub fn entity(a: std.mem.Allocator, out: *std.ArrayList(u8), html: Text) !usize {
    const end = std.mem.findScalar(u8, html[0..@min(html.len, 12)], ';') orelse {
        try out.append(a, '&');
        return 1;
    };
    const name = html[1..end];
    const point: ?u21 = if (std.mem.cutPrefix(u8, name, "#")) |digits|
        if (std.mem.cutPrefix(u8, digits, "x") orelse std.mem.cutPrefix(u8, digits, "X")) |hex|
            std.fmt.parseInt(u21, hex, 16) catch null
        else
            std.fmt.parseInt(u21, digits, 10) catch null
    else for ([_]struct { Text, u21 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", ' ' } }) |known| {
        if (std.mem.eql(u8, name, known[0])) break known[1];
    } else null;
    var buffer: [4]u8 = undefined;
    const len = if (point) |code| (if (code == 0) 0 else std.unicode.utf8Encode(code, &buffer) catch 0) else 0;
    if (len == 0) {
        try out.append(a, '&');
        return 1;
    }
    try out.appendSlice(a, buffer[0..len]);
    return end + 1;
}

/// The value of an attribute.
pub fn decoded(a: std.mem.Allocator, value: Text) error{OutOfMemory}!Text {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < value.len) {
        if (value[at] == '&') {
            at += try entity(a, &out, value[at..]);
        } else {
            try out.append(a, value[at]);
            at += 1;
        }
    }
    return out.items;
}

/// The message with a word in the place of each hidden text, for everything that shows it in short.
pub fn masked(a: std.mem.Allocator, segments: []const Segment) error{OutOfMemory}!Text {
    var out: std.ArrayList(u8) = .empty;
    for (segments) |segment| {
        const why = segment.spoiler orelse {
            try out.appendSlice(a, segment.text);
            continue;
        };
        try out.appendSlice(a, if (why.len > 0) "[Spoiler: " else "[Spoiler");
        try out.appendSlice(a, why);
        try out.append(a, ']');
    }
    return out.items;
}

fn expectSegments(html: Text, expected: Text) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    for (try parse(a, html)) |segment| {
        if (segment.spoiler) |why| try out.writer.print("{{{s}|{s}}}", .{ why, segment.text }) else try out.writer.writeAll(segment.text);
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

test "spoiler spans are found with and without a reason, and entities stay text" {
    try expectSegments("a <span data-mx-spoiler>b</span> c", "a {|b} c");
    try expectSegments("<SPAN class='x' data-mx-spoiler='the &quot;end&quot;' >&lt;i&gt;b&lt;/i&gt; &amp;amp;</SPAN>", "{the \"end\"|<i>b</i> &amp;}");
    try expectSegments("<p>x <span data-mx-spoiler=\"a>b\"><span style=\"y\">in</span> <b>bold</b></span></p><p>z&#33;&#x21;</p>", "x {a>b|in bold}\nz!!");
    try expectSegments("<mx-reply><span data-mx-spoiler>q</span></mx-reply>a<span data-mx-spoiler>s</span><br>t", "a{|s}\nt");
    try expectSegments("<span data-mx-spoiler><img alt=':cat:' src='mxc://a/b'></span>", "{|:cat:}");
    // Whatever is damaged hides more, not less.
    try expectSegments("a <span data-mx-spoiler>b <span>c</span> d", "a {|b c d}");
    try expectSegments("a <span data-mx-spoiler=>b</span>&bogus; &", "a {|b}&bogus; &");
    for ([_]Text{ "", "plain", "data-mx-spoiler", "<b data-mx-spoiler>x</b>", "<span title=\"data-mx-spoiler\">x</span>" }) |html| try expectSegments(html, "");
}

test "the short form of a message never has the hidden text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("He [Spoiler: end] and [Spoiler]", try masked(a, try parse(a, "He <span data-mx-spoiler=\"end\">dies</span> and <span data-mx-spoiler>lives</span>")));
    const long = try a.alloc(u8, max_len + 1);
    @memset(long, 'x');
    @memcpy(long[0..22], "<span data-mx-spoiler>");
    try std.testing.expectEqualStrings("[Spoiler]", try masked(a, try parse(a, long)));
}
