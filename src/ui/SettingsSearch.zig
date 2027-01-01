//! What the search of the settings looks through. The pages are its source: `Settings` draws them once
//! with the choices of a new user, out of sight, and this keeps their texts. So a new setting is found
//! without a line here, also while its page does not show it, and nothing of an account gets in.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const i18n = @import("../i18n.zig");
const Tab = @import("Settings.zig").Tab;
const SettingsSearch = @This();
const Text = []const u8;

pub const Entry = struct {
    tab: Tab,
    title: Text,
    /// What the page says about it.
    about: Text = "",
    /// The name of the page itself.
    is_page: bool = false,
    folded_title: Text,
    /// All that finds it, with the name of its page.
    folded: Text = "",
};

arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
/// Of the texts. Null before the first use.
locale: ?i18n.Locale = null,
entries: std.ArrayList(Entry) = .empty,

pub fn deinit(self: *SettingsSearch) void {
    self.arena.deinit();
    self.* = .{};
}

pub fn restart(self: *SettingsSearch, locale: i18n.Locale) void {
    _ = self.arena.reset(.retain_capacity);
    self.entries = .empty;
    self.locale = locale;
}

/// Each text of a page is a title, and the muted ones after it are about it.
pub fn addPage(self: *SettingsSearch, c: *ui.Context, sys: design.System, tab: Tab, from: usize) std.mem.Allocator.Error!void {
    var title: ?usize = null;
    for (from..c.nodes.items.len) |index| {
        const node = c.node(@intCast(index));
        if (node.content != .text or node.content.text.str.len == 0) continue;
        const text = node.content.text.str;
        const color = node.content.text.style.color orelse c.theme.text;
        if (!std.meta.eql(color, sys.tokens.on_surface_variant) and !std.meta.eql(color, c.theme.muted)) {
            title = try self.add(tab, text, false);
        } else if (title) |known| {
            const entry = &self.entries.items[known];
            entry.about = try std.mem.join(self.arena.allocator(), " ", &.{ entry.about, text });
        }
    }
}

/// The index of its entry. A page shows some texts twice.
pub fn add(self: *SettingsSearch, tab: Tab, title: Text, is_page: bool) std.mem.Allocator.Error!usize {
    const a = self.arena.allocator();
    for (self.entries.items, 0..) |entry, index| {
        if (entry.tab == tab and std.mem.eql(u8, entry.title, title)) return index;
    }
    try self.entries.append(a, .{ .tab = tab, .title = try a.dupe(u8, title), .is_page = is_page, .folded_title = try fold(a, title) });
    return self.entries.items.len - 1;
}

/// For once all pages are in.
pub fn finish(self: *SettingsSearch) std.mem.Allocator.Error!void {
    const a = self.arena.allocator();
    const locale = self.locale.?;
    for (self.entries.items) |*entry| {
        const more: struct { Text, Text } = for (synonyms) |pair| {
            if (std.mem.eql(u8, locale.tr(pair[0]), entry.title)) break .{ pair[1], locale.tr(pair[1]) };
        } else .{ "", "" };
        entry.folded = try fold(a, try std.mem.join(a, " ", &.{ entry.title, entry.about, more[0], more[1], locale.tr(entry.tab.label()) }));
    }
}

/// The indexes of the entries with a word that starts like each one of `term`, in any order: pages
/// first, then those whose title has them all, then the ones whose title has some.
pub fn find(self: *const SettingsSearch, a: std.mem.Allocator, term: Text) std.mem.Allocator.Error![]const usize {
    const folded = try fold(a, term);
    var ranked: [4]std.ArrayList(usize) = @splat(.empty);
    for (self.entries.items, 0..) |entry, index| {
        var words = std.mem.tokenizeAny(u8, folded, " \t\r\n");
        var all: usize = 0;
        var in_title: usize = 0;
        while (words.next()) |word| : (all += 1) {
            if (!hasWord(entry.folded, word)) break;
            in_title += @intFromBool(hasWord(entry.folded_title, word));
        } else if (all > 0) {
            const rank: usize = if (in_title == all) @intFromBool(!entry.is_page) else if (in_title > 0) 2 else 3;
            try ranked[rank].append(a, index);
        }
    }
    return std.mem.concat(a, usize, &.{ ranked[0].items, ranked[1].items, ranked[2].items, ranked[3].items });
}

fn hasWord(text: Text, start: Text) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, start)) |found| : (at = found + 1) {
        if (found == 0) return true;
        const before = text[found - 1];
        if (!std.ascii.isAlphanumeric(before) and before < 0x80) return true;
    }
    return false;
}

/// Small letters without the accents of Western Europe, so that "accessibilita" finds "Accessibilità".
fn fold(a: std.mem.Allocator, text: Text) std.mem.Allocator.Error!Text {
    var out: std.ArrayList(u8) = .empty;
    const view = std.unicode.Utf8View.init(text) catch return a.dupe(u8, text);
    var points = view.iterator();
    while (points.nextCodepoint()) |point| {
        const small: u21 = switch (point) {
            'A'...'Z', 0xC0...0xD6, 0xD8...0xDE => point + 32,
            else => point,
        };
        const plain: u21 = switch (small) {
            0xE0...0xE5 => 'a',
            0xE7 => 'c',
            0xE8...0xEB => 'e',
            0xEC...0xEF => 'i',
            0xF1 => 'n',
            0xF2...0xF6 => 'o',
            0xF9...0xFC => 'u',
            0x2019 => '\'',
            // An accent on its own, as macOS can write them.
            0x300...0x36F => continue,
            else => small,
        };
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(plain, &buffer) catch continue;
        try out.appendSlice(a, buffer[0..len]);
    }
    return out.items;
}

/// Other words for a title. Those of both languages find it in each.
pub const synonyms = [_][2]Text{
    .{ i18n.mark("Theme"), i18n.mark("dark light night mode skin") },
    .{ i18n.mark("Colors"), i18n.mark("colours") },
    .{ i18n.mark("Spacing"), i18n.mark("density padding") },
    .{ i18n.mark("Corner radius"), i18n.mark("rounded edges border") },
    .{ i18n.mark("Text size"), i18n.mark("font zoom bigger smaller letters") },
    .{ i18n.mark("Language"), i18n.mark("translation locale english italian") },
    .{ i18n.mark("Check spelling"), i18n.mark("spellcheck spellchecker dictionary typos") },
    .{ i18n.mark("Enter sends the message"), i18n.mark("return key send newline") },
    .{ i18n.mark("Load pictures automatically"), i18n.mark("images photos download data") },
    .{ i18n.mark("Clock"), i18n.mark("am pm hours timestamps") },
    .{ i18n.mark("Send read receipts"), i18n.mark("seen read confirmation") },
    .{ i18n.mark("Show typing indicators"), i18n.mark("is writing") },
    .{ i18n.mark("Link previews"), i18n.mark("url preview embed") },
    .{ i18n.mark("Ignored users"), i18n.mark("blocked block mute people") },
    .{ i18n.mark("Desktop notifications"), i18n.mark("alerts popup banner") },
    .{ i18n.mark("Notification sounds"), i18n.mark("mute silence audio ring") },
    .{ i18n.mark("Always use a relay"), i18n.mark("turn ip address privacy") },
    .{ i18n.mark("Reduce motion"), i18n.mark("animations") },
    .{ i18n.mark("High contrast borders"), i18n.mark("visibility legibility") },
    .{ i18n.mark("Display name"), i18n.mark("nickname username") },
    .{ i18n.mark("Change picture…"), i18n.mark("avatar photo profile") },
    .{ i18n.mark("Email addresses and phone numbers"), i18n.mark("e-mail mail contacts telephone") },
    .{ i18n.mark("Password"), i18n.mark("login security") },
    .{ i18n.mark("Deactivate account"), i18n.mark("delete close remove account") },
    .{ i18n.mark("Sign out of Zatrix"), i18n.mark("log out logout leave") },
    .{ i18n.mark("Recovery key"), i18n.mark("security key backup passphrase") },
    .{ i18n.mark("Your devices"), i18n.mark("sessions logins") },
    .{ i18n.mark("Microphone"), i18n.mark("mic input headset") },
    .{ i18n.mark("Camera"), i18n.mark("webcam video") },
};

test "words are found at their start, in any order, without case and accents" {
    const a = std.testing.allocator;
    var index: SettingsSearch = .{};
    defer index.deinit();
    index.restart(.it);
    _ = try index.add(.accessibility, "Accessibilità", true);
    _ = try index.add(.appearance, "Dimensione del testo", false);
    _ = try index.add(.appearance, "Tema", false);
    try index.finish();
    for ([_]struct { Text, []const usize }{
        .{ "ACCESSIBILITA", &.{0} },
        .{ "accessibilita\u{300}", &.{0} },
        .{ "testo dim", &.{1} },
        .{ "tema scuro", &.{2} },
        .{ "dark theme", &.{} },
        .{ "dark", &.{2} },
        .{ "esto", &.{} },
        .{ "  ", &.{} },
        .{ "\xff", &.{} },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        try std.testing.expectEqualSlices(usize, case[1], try index.find(arena.allocator(), case[0]));
    }
}
