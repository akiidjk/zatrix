//! Basic Markdown in the text of a message. What it does not understand stays as written.
const std = @import("std");
const DeepLink = @import("DeepLink.zig");
const matrix = @import("matrix");
const Text = []const u8;

/// Zatrix shows a longer text as written.
pub const max_shown = 16 * 1024;

pub const Look = packed struct { bold: bool = false, italic: bool = false, strike: bool = false, code: bool = false };
pub const Run = struct {
    start: usize,
    end: usize,
    look: Look,
    url: ?Text = null,
    /// What stands for this text: a formula with its LaTeX source, or a custom emoji with its `mxc:`
    /// address, which only `author` and `RichText` make. Or who it mentions: a Matrix ID, everyone in
    /// the room, or the role with this index in what `nameRoles` got.
    object: union(enum) { none, math: Text, emote: Text, mention: Text, room, role: usize } = .none,

    pub fn isMention(self: Run) bool {
        return switch (self.object) {
            .mention, .room, .role => true,
            .none, .math, .emote => false,
        };
    }
};
pub const Emote = struct {
    /// What is written between the colons.
    shortcode: Text,
    url: Text,
    /// What others see, if that is another name.
    name: ?Text = null,
};
pub const Block = struct {
    /// Code has the language that its fence names, or an empty one. Math has its LaTeX source.
    kind: union(enum) { text, heading: usize, quote, code: Text, math: Text },
    /// Without markers.
    text: Text,
    /// In order and apart from each other. Text between them has no style.
    runs: []const Run = &.{},
};

pub const Document = struct {
    blocks: []const Block,
    /// The Matrix IDs in the text, each once, and whether it names `@room`. Those in quotes, code
    /// and links do not count.
    user_ids: []const Text,
    room: bool,
};

/// The result borrows from `body`. Pass an arena.
pub fn parse(a: std.mem.Allocator, body: Text) error{OutOfMemory}!Document {
    return parseWith(a, body, null);
}

/// The HTML of a text by the user with formulas between dollar signs or with one of `emotes` by its
/// `:shortcode:`, or null if it has none of them. `flat` is for a text that follows a name. Pass an arena.
pub fn author(a: std.mem.Allocator, body: Text, emotes: []const Emote, flat: bool) error{OutOfMemory}!?Text {
    if (body.len > max_shown or std.mem.findAny(u8, body, "$:") == null) return null;
    const document = try parseWith(a, body, emotes);
    const has_object = found: for (document.blocks) |block| {
        if (block.kind == .math) break true;
        for (block.runs) |run| if (run.object == .math or run.object == .emote) break :found true;
    } else false;
    if (!has_object) return null;
    const text = try html(a, document, body) orelse return null;
    return if (flat and document.blocks.len == 1 and document.blocks[0].kind == .text) unwrapped(text) else text;
}

/// A text without its Markdown, so that only the mentions in it are found. Pass an arena.
pub fn mentionsIn(a: std.mem.Allocator, text: Text) error{OutOfMemory}!Block {
    var runs: std.ArrayList(Run) = .empty;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, '@')) |at| {
        i = at + 1;
        if (at > 0 and isWord(text[at - 1], '_')) continue;
        const len = userLength(text[at..]);
        if (len == 0 and !namesRoom(text[at..])) continue;
        i = at + if (len > 0) len else "@room".len;
        try runs.append(a, .{ .start = at, .end = i, .look = .{}, .object = if (len > 0) .{ .mention = text[at..i] } else .room });
    }
    return .{ .kind = .text, .text = text, .runs = runs.items };
}

/// Whether `@` and the name of a role can stand in a text for that role and nothing else.
pub fn canNameRole(name: Text) bool {
    if (name.len == 0 or std.ascii.startsWithIgnoreCase(name, "room")) return false;
    for (name, 0..) |ch, i| if (ch < ' ' or ch == '@' or ch == ':' or ch == 0x7f or hidden(name[i..])) return false;
    return true;
}

/// Marks each `@` with one of `names` behind it, in any case of its letters, outside of code and links.
/// Pass an arena.
pub fn nameRoles(a: std.mem.Allocator, blocks: []const Block, names_of: []const Text) error{OutOfMemory}![]const Block {
    if (names_of.len == 0) return blocks;
    const out = try a.dupe(Block, blocks);
    for (out) |*block| {
        if (block.kind == .code or block.kind == .math or std.mem.findScalar(u8, block.text, '@') == null) continue;
        var runs: std.ArrayList(Run) = .empty;
        var at: usize = 0;
        for (block.runs) |run| {
            try rolesIn(a, &runs, block.text, at, run.start, .{}, names_of);
            if (run.object == .none and run.url == null and !run.look.code) try rolesIn(a, &runs, block.text, run.start, run.end, run.look, names_of) else try runs.append(a, run);
            at = run.end;
        }
        try rolesIn(a, &runs, block.text, at, block.text.len, .{}, names_of);
        block.runs = runs.items;
    }
    return out;
}

/// The runs of a part of the text with one look.
fn rolesIn(a: std.mem.Allocator, runs: *std.ArrayList(Run), text: Text, from: usize, to: usize, look: Look, names_of: []const Text) !void {
    var done = from;
    var i = from;
    while (std.mem.findScalarPos(u8, text[0..to], i, '@')) |at| {
        i = at + 1;
        if (at > 0 and isWord(text[at - 1], '_')) continue;
        // The longest, as a name can start with another one.
        var best: ?usize = null;
        for (names_of, 0..) |name, index| {
            if (!std.ascii.startsWithIgnoreCase(text[i..to], name)) continue;
            const after = text[i + name.len ..];
            if (after.len > 0 and (std.ascii.isAlphanumeric(after[0]) or continues(after))) continue;
            if (best == null or name.len > names_of[best.?].len) best = index;
        }
        const role = best orelse continue;
        if (at > done and look != Look{}) try runs.append(a, .{ .start = done, .end = at, .look = look });
        i += names_of[role].len;
        try runs.append(a, .{ .start = at, .end = i, .look = look, .object = .{ .role = role } });
        done = i;
    }
    if (to > done and look != Look{}) try runs.append(a, .{ .start = done, .end = to, .look = look });
}

/// The HTML of a single paragraph without its tag.
pub fn unwrapped(paragraph: Text) Text {
    return paragraph["<p>".len .. paragraph.len - "</p>".len];
}

/// Dollar signs mean math only in what the user writes, so prices in what others wrote stay prices.
fn parseWith(a: std.mem.Allocator, body: Text, emotes: ?[]const Emote) error{OutOfMemory}!Document {
    var p: Parser = .{ .a = a, .emotes = emotes };
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (!p.endless_fence and fence(line)) if (closingFence(lines.rest())) |code_len| {
            try p.finish();
            const code = lines.rest()[0..code_len];
            try p.blocks.append(a, .{ .kind = .{ .code = language(line) }, .text = std.mem.trimEnd(u8, code, "\r\n") });
            lines.index = lines.index.? + code_len;
            // The line of the closing fence.
            _ = lines.next();
            continue;
        } else {
            p.endless_fence = true;
        };
        if (emotes != null and !p.endless_math) if (mathLines(line)) |first| if (closingMath(lines.rest())) |tex_len| {
            try p.finish();
            const start = @intFromPtr(first.ptr) - @intFromPtr(body.ptr);
            const end = lines.index.? + tex_len;
            try p.displayMath(body[start..end]);
            lines.index = end + "$$".len;
            // The rest of the line, which is empty.
            _ = lines.next();
            continue;
        } else {
            p.endless_math = true;
        };
        if (headingLevel(line)) |level| {
            try p.finish();
            p.quoting = false;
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
    return .{ .blocks = p.blocks.items, .user_ids = p.user_ids.items, .room = p.room };
}

fn fence(line: Text) bool {
    const rest = std.mem.trim(u8, line, " \r");
    // The rest of the line can name a language, which does not show. More than a word would be lost.
    return std.mem.startsWith(u8, rest, "```") and std.mem.findAny(u8, rest[3..], "` ") == null;
}

/// The language of a line that is a `fence`.
fn language(line: Text) Text {
    return std.mem.trimStart(u8, std.mem.trim(u8, line, " \r"), "`");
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

/// What follows `$$` in a line that starts with it and does not close it.
fn mathLines(line: Text) ?Text {
    const rest = std.mem.cutPrefix(u8, std.mem.trimStart(u8, line, " "), "$$") orelse return null;
    return if (std.mem.find(u8, rest, "$$") == null) rest else null;
}

/// The length of the formula before a `$$` that ends a line.
pub fn closingMath(rest: Text) ?usize {
    const end = std.mem.find(u8, rest, "$$") orelse return null;
    const after = rest[end + 2 ..];
    const line = after[0 .. std.mem.findScalar(u8, after, '\n') orelse after.len];
    return if (std.mem.trim(u8, line, " \r").len == 0) end else null;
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
    user_ids: std.ArrayList(Text) = .empty,
    room: bool = false,
    open: bool = false,
    quoting: bool = false,
    /// No fence closes any more, so none is looked for again.
    endless_fence: bool = false,
    endless_math: bool = false,
    /// Not null in a text by the user, where formulas and these emojis count.
    emotes: ?[]const Emote = null,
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

    fn emitObject(p: *Parser, text: Text, look: Look, object: @FieldType(Run, "object")) !void {
        const start = p.out.items.len;
        try p.out.appendSlice(p.a, text);
        try p.runs.append(p.a, .{ .start = start, .end = p.out.items.len, .look = look, .object = object });
    }

    fn displayMath(p: *Parser, source: Text) !void {
        const tex = std.mem.trim(u8, source, " \t\r\n");
        if (tex.len == 0) return;
        try p.blocks.append(p.a, .{ .kind = .{ .math = tex }, .text = tex });
    }

    fn mention(p: *Parser, user: Text) !void {
        // More do not fit into an event.
        if (p.user_ids.items.len == 2048) return;
        for (p.user_ids.items) |known| if (std.mem.eql(u8, known, user)) return;
        try p.user_ids.append(p.a, user);
    }

    /// Each level sets another part of `look`, so it nests at most three deep.
    fn inlineText(p: *Parser, s: Text, look: Look) error{OutOfMemory}!void {
        if (look == Look{}) p.line = s;
        // A marker without an end has none for later ones either, so a long line is not searched
        // again and again.
        var endless: [8]bool = @splat(false);
        var plain: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const ch = s[i];
            if (ch == '\\' and i + 1 < s.len and std.mem.findScalar(u8, "\\`*_~[$", s[i + 1]) != null) {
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
            if ((ch == 'h' or ch == 'm') and (i == 0 or !std.ascii.isAlphanumeric(s[i - 1]))) {
                const len = urlLength(s[i..]);
                if (len > 0) {
                    try p.emit(s[plain..i], look, null);
                    try p.emit(s[i..][0..len], look, s[i..][0..len]);
                    i += len;
                    plain = i;
                    continue;
                }
            }
            if (ch == '@' and (i == 0 or !isWord(s[i - 1], '_'))) {
                const len = userLength(s[i..]);
                if (len > 0) {
                    // Its underscores are no markers.
                    const user = s[i..][0..len];
                    if (!p.quoting) try p.mention(user);
                    try p.emit(s[plain..i], look, null);
                    try p.emitObject(user, look, .{ .mention = user });
                    i += len;
                    plain = i;
                    continue;
                }
                if (namesRoom(s[i..])) {
                    if (!p.quoting) p.room = true;
                    try p.emit(s[plain..i], look, null);
                    try p.emitObject("@room", look, .room);
                    i += "@room".len;
                    plain = i;
                    continue;
                }
            }
            const doubled = i + 1 < s.len and s[i + 1] == ch;
            if (ch == '$' and p.emotes != null and !endless[if (doubled) 7 else 6]) {
                const len: usize = if (doubled) 2 else 1;
                const end = (if (doubled) std.mem.findPos(u8, s, i + 2, "$$") else closingDollar(s, i + 1)) orelse {
                    endless[if (doubled) 7 else 6] = true;
                    i += len;
                    continue;
                };
                const tex = std.mem.trim(u8, s[i + len .. end], " ");
                if (tex.len == 0 or (!doubled and s[i + 1] == ' ')) {
                    i += len;
                    continue;
                }
                try p.emit(s[plain..i], look, null);
                i = end + len;
                plain = i;
                if (doubled and p.open and !p.quoting and look == Look{}) {
                    // It gets a line of its own.
                    // The text of a run stays whole, or the run would end behind it.
                    const styled = if (p.runs.items.len > 0) p.runs.items[p.runs.items.len - 1].end else 0;
                    p.out.items.len = @max(styled, std.mem.trimEnd(u8, p.out.items, " \n").len);
                    if (p.out.items.len > 0) try p.finish();
                    try p.displayMath(tex);
                    p.open = std.mem.trim(u8, s[i..], " \r").len > 0;
                    if (!p.open) return;
                } else try p.emitObject(tex, look, .{ .math = tex });
                continue;
            }
            if (ch == ':') if (p.emotes) |emotes| if (emoteAt(emotes, s[i..])) |emote| {
                try p.emit(s[plain..i], look, null);
                const len = emote.shortcode.len + 2;
                try p.emitObject(if (emote.name) |name| try std.mem.concat(p.a, u8, &.{ ":", name, ":" }) else s[i..][0..len], look, .{ .emote = emote.url });
                i += len;
                plain = i;
                continue;
            };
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

/// The dollar sign that ends a formula, as opposed to one that starts an amount.
pub fn closingDollar(s: Text, from: usize) ?usize {
    var at = from;
    while (std.mem.findScalarPos(u8, s, at, '$')) |end| : (at = end + 1) {
        if (end == from or s[end - 1] == ' ' or s[end - 1] == '\\') continue;
        if (end + 1 == s.len or !(std.ascii.isDigit(s[end + 1]) or s[end + 1] == '$')) return end;
    }
    return null;
}

fn emoteAt(emotes: []const Emote, s: Text) ?Emote {
    // No shortcode is longer.
    const end = std.mem.findScalarPos(u8, s[0..@min(s.len, 111)], 1, ':') orelse return null;
    for (emotes) |emote| if (std.mem.eql(u8, emote.shortcode, s[1..end])) return emote;
    return null;
}

/// The length of the Matrix ID that `s` starts with, without the punctuation of the sentence.
fn userLength(s: Text) usize {
    // No Matrix ID is longer, and a long line of `@` would take a long search for each.
    const local = std.mem.findScalar(u8, s[0..@min(s.len, 255)], ':') orelse return 0;
    if (local == 1) return 0;
    for (s[1..local]) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "._=-/+", ch) == null) return 0;
    var end = local + 1;
    while (end < s.len and end <= 255 and (std.ascii.isAlphanumeric(s[end]) or s[end] == '.' or s[end] == '-')) end += 1;
    // The rest of the name would make it another server, and a web address is none.
    if (continues(s[end..]) or std.mem.startsWith(u8, s[end..], "://")) return 0;
    if (std.mem.findPos(u8, s[0..end], local, "..")) |dots| end = dots;
    while (s[end - 1] == '.' or s[end - 1] == '-') end -= 1;
    if (end < s.len and s[end] == ':') {
        var port = end + 1;
        while (port < s.len and port <= end + 5 and std.ascii.isDigit(s[port])) port += 1;
        if (port > end + 1 and (port == s.len or !(std.ascii.isAlphanumeric(s[port]) or continues(s[port..])))) end = port;
    }
    _ = matrix.UserId.parseHistorical(s[0..end]) catch return 0;
    return end;
}

/// Whether a letter beyond ASCII or `_` follows, not punctuation or a picture.
fn continues(s: Text) bool {
    if (s.len == 0) return false;
    return switch (s[0]) {
        '_' => true,
        0x80...0xff => !(s[0] == 0xc2 or s[0] == 0xe2 or s[0] >= 0xf0 or std.mem.startsWith(u8, s, "\xe3\x80") or
            (s.len > 2 and s[0] == 0xef and s[1] == 0xbc and s[2] < 0xa0)),
        else => false,
    };
}

/// Whether `s` starts with `@room` as a word of its own, and not with a part of `@room/x`.
fn namesRoom(s: Text) bool {
    if (!std.mem.startsWith(u8, s, "@room")) return false;
    const rest = s[5..];
    if (rest.len == 0) return true;
    return switch (rest[0]) {
        '-', '/' => false,
        '.' => rest.len == 1 or !std.ascii.isAlphanumeric(rest[1]),
        else => |ch| !std.ascii.isAlphanumeric(ch) and !continues(rest),
    };
}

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

/// The length of the web address or Matrix URI that `s` starts with, without the punctuation of the
/// sentence.
pub fn urlLength(s: Text) usize {
    const scheme: usize = for ([_]Text{ "https://", "http://", "matrix:r/", "matrix:roomid/", "matrix:u/" }) |start| {
        if (std.mem.startsWith(u8, s, start)) break start.len;
    } else return 0;
    const is_matrix = s[0] == 'm';
    if (scheme == s.len or !(std.ascii.isAlphanumeric(s[scheme]) or s[scheme] >= 0x80 or is_matrix and std.mem.findScalar(u8, "%_-", s[scheme]) != null)) return 0;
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
    // The ID of a message can end with an underscore.
    const marks: Text = if (DeepLink.isLink(s[0..end])) ".,;:!?'*~" else ".,;:!?'*_~";
    trim: while (end > scheme) {
        if (std.mem.findScalar(u8, marks, s[end - 1]) != null) {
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
pub fn hidden(s: Text) bool {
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

/// The host of a web address, without a user name, which could pose as one. A Matrix URI has none, so it
/// shows whole.
pub fn host(url: Text) Text {
    const rest = url[(std.mem.find(u8, url, "://") orelse return url) + 3 ..];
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

/// The HTML of a message for other clients, or null if it would show nothing more than the text.
pub fn html(a: std.mem.Allocator, document: Document, body: Text) error{OutOfMemory}!?Text {
    if (body.len > max_shown or isPlain(document.blocks, body)) return null;
    var out: std.Io.Writer.Allocating = .init(a);
    writeHtml(&out.writer, document.blocks) catch return error.OutOfMemory;
    return if (fits(body, out.written(), document.user_ids)) out.written() else null;
}

/// An event has at most 64 KiB, encryption adds a third, and an edit holds the body and the
/// mentions twice.
fn fits(body: Text, formatted: Text, user_ids: []const Text) bool {
    var size = 2 * jsonSize(body) + jsonSize(formatted);
    for (user_ids) |user| size += 2 * (user.len + 3);
    return size <= 44 * 1024;
}

/// HTML that shows the text exactly as it was typed, or null if it is too long.
pub fn literalHtml(a: std.mem.Allocator, body: Text) error{OutOfMemory}!?Text {
    var out: std.Io.Writer.Allocating = .init(a);
    escape(&out.writer, body, true) catch return error.OutOfMemory;
    return if (body.len <= max_shown and fits(body, out.written(), &.{})) out.written() else null;
}

/// HTML that hides the text until the reader asks for it, or null if it is too long.
pub fn spoilerHtml(a: std.mem.Allocator, reason: Text, text: Text) error{OutOfMemory}!?Text {
    var out: std.Io.Writer.Allocating = .init(a);
    writeSpoiler(&out.writer, reason, text) catch return error.OutOfMemory;
    return if (fits(text, out.written(), &.{})) out.written() else null;
}

fn writeSpoiler(w: *std.Io.Writer, reason: Text, text: Text) std.Io.Writer.Error!void {
    try w.writeAll("<span data-mx-spoiler");
    if (reason.len > 0) {
        try w.writeAll("=\"");
        try escape(w, reason, false);
        try w.writeAll("\"");
    }
    try w.writeAll(">");
    try escape(w, text, true);
    try w.writeAll("</span>");
}

/// Whether HTML has no more than text and line breaks, so its author wanted no formatting.
pub fn isLiteral(formatted: Text) bool {
    var rest = formatted;
    while (std.mem.findScalar(u8, rest, '<')) |at| {
        rest = rest[at..];
        const len = for ([_]Text{ "<br>", "<br/>", "<br />" }) |tag| {
            if (std.mem.startsWith(u8, rest, tag)) break tag.len;
        } else return false;
        rest = rest[len..];
    }
    return true;
}

fn jsonSize(text: Text) usize {
    var size = text.len;
    for (text) |ch| size += switch (ch) {
        '"', '\\', '\n', '\r', '\t' => 1,
        0...8, 0x0b, 0x0c, 0x0e...0x1f => 5,
        else => 0,
    };
    return size;
}

fn isPlain(blocks: []const Block, body: Text) bool {
    if (blocks.len != 1 or blocks[0].kind != .text or !std.mem.eql(u8, blocks[0].text, body)) return false;
    // Other clients find web addresses themselves.
    for (blocks[0].runs) |run| if (run.look != Look{} or run.object != .none and run.object != .room) return false;
    return true;
}

fn writeHtml(w: *std.Io.Writer, blocks: []const Block) std.Io.Writer.Error!void {
    for (blocks) |block| switch (block.kind) {
        .text => {
            try w.writeAll("<p>");
            try writeRuns(w, block);
            try w.writeAll("</p>");
        },
        .heading => |level| {
            try w.print("<h{d}>", .{level});
            try writeRuns(w, block);
            try w.print("</h{d}>", .{level});
        },
        .quote => {
            try w.writeAll("<blockquote>");
            try writeRuns(w, block);
            try w.writeAll("</blockquote>");
        },
        .code => |name| {
            try w.writeAll("<pre><code");
            if (name.len > 0) {
                try w.writeAll(" class=\"language-");
                try escape(w, name, false);
                try w.writeAll("\"");
            }
            try w.writeAll(">");
            try escape(w, block.text, false);
            try w.writeAll("</code></pre>");
        },
        .math => |tex| {
            try w.writeAll("<div data-mx-maths=\"");
            try escape(w, tex, false);
            try w.writeAll("\"><code>");
            try escape(w, tex, false);
            try w.writeAll("</code></div>");
        },
    };
}

fn writeRuns(w: *std.Io.Writer, block: Block) std.Io.Writer.Error!void {
    var at: usize = 0;
    for (block.runs) |run| {
        try escape(w, block.text[at..run.start], true);
        if (run.url) |url| {
            try w.writeAll("<a href=\"");
            try escape(w, url, false);
            try w.writeAll("\">");
        }
        if (run.look.bold) try w.writeAll("<strong>");
        if (run.look.italic) try w.writeAll("<em>");
        if (run.look.strike) try w.writeAll("<del>");
        if (run.look.code) try w.writeAll("<code>");
        switch (run.object) {
            .none, .room, .role => try escape(w, block.text[run.start..run.end], !run.look.code),
            .mention => |user| {
                try w.writeAll("<a href=\"");
                try writeUserLink(w, user);
                try w.writeAll("\">");
                try escape(w, user, false);
                try w.writeAll("</a>");
            },
            .math => |tex| {
                try w.writeAll("<span data-mx-maths=\"");
                try escape(w, tex, false);
                try w.writeAll("\"><code>");
                try escape(w, tex, false);
                try w.writeAll("</code></span>");
            },
            .emote => |url| {
                try w.writeAll("<img data-mx-emoticon src=\"");
                try escape(w, url, false);
                for ([_]Text{ "\" alt=\"", "\" title=\"" }) |attribute| {
                    try w.writeAll(attribute);
                    try escape(w, block.text[run.start..run.end], false);
                }
                try w.writeAll("\" height=\"32\">");
            },
        }
        if (run.look.code) try w.writeAll("</code>");
        if (run.look.strike) try w.writeAll("</del>");
        if (run.look.italic) try w.writeAll("</em>");
        if (run.look.bold) try w.writeAll("</strong>");
        if (run.url != null) try w.writeAll("</a>");
        at = run.end;
    }
    try escape(w, block.text[at..], true);
}

/// Every client shows this address as a mention of the user.
fn writeUserLink(w: *std.Io.Writer, user: Text) std.Io.Writer.Error!void {
    try w.writeAll("https://matrix.to/#/");
    try std.Uri.Component.percentEncode(w, user, struct {
        fn stays(ch: u8) bool {
            return std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "@:.-_~", ch) != null;
        }
    }.stays);
}

/// `flowing` text would lose its line breaks and indentation.
fn escape(w: *std.Io.Writer, text: Text, flowing: bool) std.Io.Writer.Error!void {
    for (text, 0..) |ch, i| switch (ch) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\n' => try w.writeAll(if (flowing) "<br>" else "\n"),
        ' ' => try w.writeAll(if (flowing and i > 0 and (text[i - 1] == ' ' or text[i - 1] == '\n')) "&nbsp;" else " "),
        else => try w.writeByte(ch),
    };
}

test "literal and spoiler HTML escape everything, and only literal HTML counts as unformatted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const literal = (try literalHtml(a, "*a* <b>&\n  \"x\"")).?;
    try std.testing.expectEqualStrings("*a* &lt;b&gt;&amp;<br>&nbsp;&nbsp;&quot;x&quot;", literal);
    try std.testing.expect(isLiteral(literal) and isLiteral("a<br/>b<br />") and !isLiteral("a <em>b</em>") and !isLiteral("a <"));
    const spoiler = (try spoilerHtml(a, "\"><script>", "<img>")).?;
    try std.testing.expectEqualStrings("<span data-mx-spoiler=\"&quot;&gt;&lt;script&gt;\">&lt;img&gt;</span>", spoiler);
    try std.testing.expect(!isLiteral(spoiler));
    const long: [max_shown + 1]u8 = @splat('<');
    try std.testing.expectEqual(null, try literalHtml(a, &long));
    try std.testing.expectEqual(null, try spoilerHtml(a, "", &long));
}

fn expectAuthored(body: Text, expected: ?Text) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const emotes: []const Emote = &.{ .{ .shortcode = "cat_wave", .url = "mxc://x.test/cat" }, .{ .shortcode = "a<b", .url = "mxc://x.test/a\"b" } };
    const got = try author(arena.allocator(), body, emotes, false);
    if (expected) |wanted| try std.testing.expectEqualStrings(wanted, got orelse return error.NoHtml) else try std.testing.expectEqual(null, got);
}

test "formulas between dollar signs are sent as math, and amounts of money are not" {
    try expectAuthored("so $a<b$, **ok**", "<p>so <span data-mx-maths=\"a&lt;b\"><code>a&lt;b</code></span>, <strong>ok</strong></p>");
    try expectAuthored("*$x_1*y*2$*", "<p><em><span data-mx-maths=\"x_1*y*2\"><code>x_1*y*2</code></span></em></p>");
    try expectAuthored("$$x^2$$", "<div data-mx-maths=\"x^2\"><code>x^2</code></div>");
    try expectAuthored("a $$x$$ b", "<p>a</p><div data-mx-maths=\"x\"><code>x</code></div><p> b</p>");
    try expectAuthored("a\n$$\nx\n+y\n$$\nb", "<p>a</p><div data-mx-maths=\"x\n+y\"><code>x\n+y</code></div><p>b</p>");
    // What a run ends with stays, as code with a blank does.
    try expectAuthored("`x ` $$y$$", "<p><code>x </code></p><div data-mx-maths=\"y\"><code>y</code></div>");
    try expectAuthored("` `$$y$$ z", "<p><code> </code></p><div data-mx-maths=\"y\"><code>y</code></div><p> z</p>");
    try expectAuthored("**a** `b` \n $$y$$", "<p><strong>a</strong> <code>b</code></p><div data-mx-maths=\"y\"><code>y</code></div>");
    try expectAuthored("> $$x$$", "<blockquote><span data-mx-maths=\"x\"><code>x</code></span></blockquote>");
    for ([_]Text{ "$5 and $10", "it costs 5$ or 6 $", "$ x $", "$$", "$$$$", "$", "$$a\nb", "$HOME", "`$x$`", "```\n$x$\n```", "\\$x\\$", "$x$2" }) |plain| try expectAuthored(plain, null);
}

test "known shortcodes are sent as custom emojis, and nothing else is" {
    try expectAuthored("hi :cat_wave:", "<p>hi <img data-mx-emoticon src=\"mxc://x.test/cat\" alt=\":cat_wave:\" title=\":cat_wave:\" height=\"32\"></p>");
    try expectAuthored(":a<b:", "<p><img data-mx-emoticon src=\"mxc://x.test/a&quot;b\" alt=\":a&lt;b:\" title=\":a&lt;b:\" height=\"32\"></p>");
    for ([_]Text{ ":cat:", "at 10:30:15", ":cat_wave", "`:cat_wave:`", "::", ":" }) |plain| try expectAuthored(plain, null);
}

test "roles are found by their name, the longest first, and not in code, links or other words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const roles = [_]Text{ "Night", "Night shift", "Ops" };
    for ([_]struct { Text, []const usize }{
        .{ "@Night shift, @ops and @Night!", &.{ 1, 2, 0 } },
        .{ "**hey @Ops you**", &.{2} },
        .{ "mail@Ops @Opsy `@Ops` @Ops_x [@Ops](https://a.example) @ops:a.example", &.{} },
    }) |case| {
        const blocks = try nameRoles(a, (try parse(a, case[0])).blocks, &roles);
        var found: std.ArrayList(usize) = .empty;
        var at: usize = 0;
        for (blocks[0].runs) |run| {
            try std.testing.expect(run.start >= at and run.end > run.start);
            at = run.end;
            if (run.object == .role) try found.append(a, run.object.role);
        }
        try std.testing.expectEqualSlices(usize, case[1], found.items);
    }
    for ([_]Text{ "", "room", "Room crew", "a:b", "x@y", "a\nb" }) |name| try std.testing.expect(!canNameRole(name));
    try std.testing.expect(canNameRole("Équipe du soir"));
}

test "a plain text shows only its mentions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const block = try mentionsIn(arena.allocator(), "*a* @bob:x.test, @room mail@bob:x.test @roomy");
    try std.testing.expectEqual(2, block.runs.len);
    try std.testing.expectEqualStrings("@bob:x.test", block.runs[0].object.mention);
    try std.testing.expect(block.runs[1].object == .room);
}

fn expectBlocks(body: Text, expected: Text) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    for ((try parse(a, body)).blocks) |block| {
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
    for ([_]Text{ "*a ", "_a ", "**a ", "[", "`a", "~~a ", "> ", "```\n", "```a\n", "http://(", "http://a(", "[a](", "\\", "[a](http://a", "@", "@a", "@a:b ", "@a:", "@a:b@", "$a ", "$a", "$$a\n", "$$", ":a" }) |part| {
        var body: [max_shown]u8 = undefined;
        for (&body, 0..) |*ch, index| ch.* = part[index % part.len];
        const start = std.Io.Clock.awake.now(std.testing.io);
        _ = try parse(arena.allocator(), &body);
        _ = try author(arena.allocator(), &body, &.{.{ .shortcode = "b", .url = "mxc://x/y" }}, false);
        // What grows with the square of the length takes seconds here.
        try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 2000);
    }
}

test "the HTML shows what Zatrix shows, and escapes the text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2]Text{
        .{ "a **b *c*** ~~d~~ `<e>`", "<p>a <strong>b </strong><strong><em>c</em></strong> <del>d</del> <code>&lt;e&gt;</code></p>" },
        .{ "```zig\nx\n```", "<pre><code class=\"language-zig\">x</code></pre>" },
        .{ "```a\"><b>\nx\n```", "<pre><code class=\"language-a&quot;&gt;&lt;b&gt;\">x</code></pre>" },
        .{ "# T\n<script>&\n> q\n```\n<b>\n  \"x\"\n```", "<h1>T</h1><p>&lt;script&gt;&amp;</p><blockquote>q</blockquote><pre><code>&lt;b&gt;\n  &quot;x&quot;</code></pre>" },
        .{ "- a\n  - b", "<p>• a<br>&nbsp;&nbsp;• b</p>" },
        .{ "[in](https://a.example/?a=1&b='2)", "<p><a href=\"https://a.example/?a=1&amp;b='2\">in</a></p>" },
        .{ "\\*a\\*", "<p>*a*</p>" },
        .{ "a  `b  c`", "<p>a &nbsp;<code>b  c</code></p>" },
        .{ "@a_b_c:x.test", "<p><a href=\"https://matrix.to/#/@a_b_c:x.test\">@a_b_c:x.test</a></p>" },
    }) |case| try std.testing.expectEqualStrings(case[1], (try html(a, try parse(a, case[0]), case[0])).?);
    for ([_]Text{ "", "hi", "a < b & c\n\nd", "see https://a.example/x_y", "@room hi" }) |plain|
        try std.testing.expectEqual(null, try html(a, try parse(a, plain), plain));
    var body: [max_shown]u8 = undefined;
    for ([_]Text{ "**a** ", "\\q**a** " }) |part| {
        for (&body, 0..) |*ch, i| ch.* = part[i % part.len];
        try std.testing.expectEqual(null, try html(a, try parse(a, &body), &body));
    }
}

test "Matrix IDs in the text are mentions, except in code, quotes and links" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bob: []const Text = &.{"@bob:x.test"};
    for ([_]struct { Text, []const Text, bool }{
        .{ "@bob:x.test hi", bob, false },
        .{ "hi (@bob:x.test), @bob:x.test: ok", bob, false },
        .{ "**@bob:x.test**.", bob, false },
        .{ "@_irc_bob:x.test:8448 is _here_", &.{"@_irc_bob:x.test:8448"}, false },
        .{ "@bob:x.test and\n- @eve:y.test", &.{ "@bob:x.test", "@eve:y.test" }, false },
        .{ "@room: hi", &.{}, true },
        .{ "hi @room, @rooms", &.{}, true },
        .{ "> q\n# @bob:x.test and @room", bob, true },
        .{ "«@bob:x.test» @bob:x.test。 @bob:x.test:hello @bob:x.test...ok", bob, false },
        .{ "hi @room:https://a.example/x", &.{}, true },
        .{ "@bob:https://a.example @bob:bücher.example @bob:exampleé.com @bob:x.é @bob:x.test_foo", &.{}, false },
        .{ "@room/pkg @room-mates @room.example @roomé @room_x", &.{}, false },
        .{ "`@bob:x.test` `@room` https://matrix.to/#/@bob:x.test a@bob:x.test @bob: @:x @", &.{}, false },
        .{ "> @bob:x.test @room\n```\n@bob:x.test @room\n```\n@rooms me@room", &.{}, false },
    }) |case| {
        const document = try parse(a, case[0]);
        try std.testing.expectEqualDeep(case[1], document.user_ids);
        try std.testing.expectEqual(case[2], document.room);
    }
    try expectBlocks("@bob:https://a.example/x", "text(@bob:<@https://a.example/x:https://a.example/x>)");
    try expectBlocks("@_irc_bob:x.test is _here_", "text(<:@_irc_bob:x.test> is <i:here>)");
}
