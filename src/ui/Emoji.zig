//! All emojis that people choose from, with their names and keywords.
const std = @import("std");
const i18n = @import("../i18n.zig");
const Text = []const u8;

pub const Entry = struct {
    text: Text,
    name: Text,
    /// Other words for it, for the search.
    keywords: Text,
    category: u8,
    /// A skin tone can follow its first code point.
    toned: bool,
};

pub const Category = struct { name: Text, icon: Text };

/// In the order of the data.
pub const categories = [_]Category{
    .{ .name = i18n.mark("Smileys & Emotion"), .icon = "😀" },
    .{ .name = i18n.mark("People & Body"), .icon = "👋" },
    .{ .name = i18n.mark("Animals & Nature"), .icon = "🐻" },
    .{ .name = i18n.mark("Food & Drink"), .icon = "🍔" },
    .{ .name = i18n.mark("Travel & Places"), .icon = "🚗" },
    .{ .name = i18n.mark("Activities"), .icon = "⚽" },
    .{ .name = i18n.mark("Objects"), .icon = "💡" },
    .{ .name = i18n.mark("Symbols"), .icon = "💯" },
    .{ .name = i18n.mark("Flags"), .icon = "🏁" },
};

const modifiers = [_]Text{ "🏻", "🏼", "🏽", "🏾", "🏿" };
/// The longest emoji with a skin tone.
pub const max_len = 48;

const data = @embedFile("emoji.tsv");
const max_count = 2048;
var table: [max_count]Entry = undefined;
var count: usize = 0;

/// Only for the thread of the UI, as the first call reads the data.
pub fn all() []const Entry {
    if (count > 0) return table[0..count];
    var category: u8 = 0;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#' and std.mem.startsWith(u8, line, "# ")) continue;
        if (line[0] == '=') {
            for (categories, 0..) |c, i| if (std.mem.eql(u8, c.name, line[1..])) {
                category = @intCast(i);
            };
            continue;
        }
        var parts = std.mem.splitScalar(u8, line, '\t');
        table[n] = .{
            .text = parts.first(),
            .name = parts.next() orelse "",
            .keywords = parts.next() orelse "",
            .category = category,
            .toned = std.mem.eql(u8, parts.next() orelse "", "+"),
        };
        n += 1;
    }
    count = n;
    return table[0..n];
}

/// The emoji that `text` is, in any skin tone.
pub fn find(text: Text) ?usize {
    const tone: u3 = for (modifiers, 1..) |modifier, n| {
        if (std.mem.find(u8, text, modifier) != null) break @intCast(n);
    } else 0;
    var buf: [max_len]u8 = undefined;
    for (all(), 0..) |entry, i| if (std.mem.eql(u8, withTone(entry, tone, &buf), text)) return i;
    return null;
}

/// Whether every word of `query` is in the name or the keywords. Smaller is better.
pub fn rank(entry: Entry, query: Text) ?u8 {
    var best: u8 = 0;
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |word| {
        const at: u8 = if (std.ascii.startsWithIgnoreCase(entry.name, word))
            0
        else if (startsWord(entry.name, word))
            1
        else if (startsWord(entry.keywords, word))
            2
        else
            return null;
        best = @max(best, at);
    }
    return best;
}

fn startsWord(text: Text, word: Text) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCase(text[from..], word)) |found| {
        const at = from + found;
        if (at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) return true;
        from = at + 1;
    }
    return false;
}

/// `entry` in one of the five skin tones, or as it is for 0.
pub fn withTone(entry: Entry, tone: u3, buf: *[max_len]u8) Text {
    if (tone == 0 or !entry.toned) return entry.text;
    const first = std.unicode.utf8ByteSequenceLength(entry.text[0]) catch return entry.text;
    // The tone takes the place of the selector for the coloured form.
    const selector = "\u{fe0f}";
    const rest = entry.text[first..];
    const after = if (std.mem.startsWith(u8, rest, selector)) rest[selector.len..] else rest;
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ entry.text[0..first], modifiers[tone - 1], after }) catch entry.text;
}

test "the data has every category in order, and names, keywords and skin tones are found" {
    const entries = all();
    try std.testing.expect(entries.len > 1800);
    var seen: usize = 0;
    for (entries) |entry| {
        try std.testing.expect(entry.text.len > 0 and entry.name.len > 0 and entry.text.len + 4 <= max_len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(entry.text));
        if (entry.category == seen + 1) seen += 1;
        try std.testing.expectEqual(seen, entry.category);
    }
    try std.testing.expectEqual(categories.len - 1, seen);
    for (categories) |category| try std.testing.expect(find(category.icon) != null);
    // The keycap is no comment.
    try std.testing.expect(find("#️⃣") != null);
    for ([_]Text{ "👍🏽", "☝🏿", "👩🏻‍🚀" }, [_]Text{ "👍", "☝️", "👩‍🚀" }) |toned, plain| try std.testing.expectEqual(find(plain).?, find(toned).?);
    try std.testing.expectEqual(null, find("🎉🏽"));

    const party = entries[find("🎉").?];
    try std.testing.expectEqual(0, rank(party, "party"));
    try std.testing.expectEqual(1, rank(party, "POP"));
    try std.testing.expectEqual(2, rank(party, "tada"));
    try std.testing.expectEqual(null, rank(party, "party cat"));
    try std.testing.expectEqual(null, rank(party, "arty"));

    var buf: [max_len]u8 = undefined;
    try std.testing.expectEqualStrings("👍🏽", withTone(entries[find("👍").?], 3, &buf));
    try std.testing.expectEqualStrings("☝🏿", withTone(entries[find("☝️").?], 5, &buf));
    try std.testing.expectEqualStrings("👩🏻‍🚀", withTone(entries[find("👩‍🚀").?], 1, &buf));
    try std.testing.expectEqualStrings("🎉", withTone(party, 3, &buf));
    try std.testing.expectEqualStrings("👍", withTone(entries[find("👍").?], 0, &buf));
}
