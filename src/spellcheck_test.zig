//! Spelling in the composer: which words are looked at, and what the user can do about a wrong one.
//! The dictionary is always a fake one, except for one test of Enchant with a dictionary of its own.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const i18n = @import("i18n.zig");
const spellcheck = @import("spellcheck.zig");
const Markdown = @import("client/Markdown.zig");
const Spellcheck = @import("ui/Spellcheck.zig");
const moderation_test = @import("moderation_test.zig");
const App = moderation_test.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const room = "!room:matrix.test";
const alice = "@alice:matrix.test";

fn expectWords(text: Text, expected: []const Text) !void {
    var words: spellcheck.Words = .{ .text = text };
    errdefer std.debug.print("in: {s}\n", .{text});
    for (expected) |word| {
        const range = words.next() orelse return error.TooFewWords;
        try expectEqualStrings(word, text[range.start..range.end]);
    }
    if (words.next()) |range| {
        std.debug.print("extra: {s}\n", .{text[range.start..range.end]});
        return error.TooManyWords;
    }
}

test "words are found with their accents and apostrophes, and without what is around them" {
    try expectWords("", &.{});
    try expectWords("Hello, (big) world! \"Yes\"", &.{ "Hello", "big", "world", "Yes" });
    try expectWords("don't l’acqua 'quoted' dogs'", &.{ "don't", "l’acqua", "quoted", "dogs" });
    try expectWords("perché città\nnaïve e\u{301}te\u{301}", &.{ "perché", "città", "naïve", "e\u{301}te\u{301}" });
    try expectWords("well-known and/or привет 🎉party🎉", &.{ "well", "known", "and", "or", "привет", "party" });
    // One letter says nothing, and these scripts have no spaces between words.
    // An accent of its own is no second one.
    try expectWords("è e\u{300} o\u{302}\u{301}", &.{});
    try expectWords("a I x 日本語 ภาษา ×÷ … — «già»", &.{"già"});
    try expectWords("bro\xffken \xe2\x82", &.{ "bro", "ken" });
    try expectWords("**bold** _slanted_ ~~gone~~", &.{ "bold", "slanted", "gone" });
}

test "numbers, names of files and words with digits are left out" {
    try expectWords("42 3.14 1,000 2nd h264 v1.2.3 snake_case notes.txt example.com 10:30", &.{});
    try expectWords("The end. Next", &.{ "The", "end", "Next" });
    try expectWords(&@as([spellcheck.max_word + 1]u8, @splat('x')), &.{});
}

test "addresses, Matrix identifiers and commands are left out" {
    try expectWords("see https://exmaple.test/teh?q=wrng now", &.{ "see", "now" });
    try expectWords("HTTP://EXMAPLE.test (http://wrng.test) end", &.{"end"});
    try expectWords("[teh link](https://wrng.test/a) end", &.{ "teh", "link", "end" });
    try expectWords("matrix:u/wrng:srvr.test MATRIX:r/wrng the matrix: film", &.{ "the", "matrix", "film" });
    try expectWords("hi @wrng:srvr.test, #wrng:srvr.test and !wrng:srvr.test ok", &.{ "hi", "and", "ok" });
    try expectWords("(@wrng) wrng.usr@srvr.test mailto:wrng www.wrng.test mxc://srvr/wrng", &.{});
    // The IDs of rooms of version 12 have no server.
    try expectWords("!31hneApxJ_1o-63DmFrpeqnkFfWppnzWso1JvH3ogLM good!", &.{"good"});
    try expectWords("$wrng:srvr.test ($Wrng-evnt_id) and $-wrng costs", &.{ "and", "costs" });
    try expectWords("# Title", &.{"Title"});
    try expectWords("/topic Nwe things", &.{ "Nwe", "things" });
    try expectWords("//wrng /usr/lib text", &.{"text"});
}

test "code is left out, inline and in blocks" {
    try expectWords("use `wrng cll` here", &.{ "use", "here" });
    try expectWords("a``wrng ` cll``b good", &.{"good"});
    try expectWords("an unclosed ` tick", &.{ "an", "unclosed", "tick" });
    try expectWords("one ` two\n\nthree ` four", &.{ "one", "two", "three", "four" });
    try expectWords("before\n```zig\nwrng ``\n\ncll\n```\nafter", &.{ "before", "after" });
    try expectWords("before\n  ~~~~\nwrng\n~~~\ncll\n~~~~  \nafter", &.{ "before", "after" });
    try expectWords("before\n```\nwrng never closed", &.{"before"});
}

test "formulas are left out, and amounts of money are not formulas" {
    try expectWords("so $\\frac{wrng}{cll} + teh$ holds", &.{ "so", "holds" });
    try expectWords("a$$wrng = cll$$good ($teh$) fine", &.{ "good", "fine" });
    try expectWords("before\n$$\nwrng\n\n+ cll\n$$\nafter", &.{ "before", "after" });
    try expectWords("it costs $5 or teh $6 there", &.{ "it", "costs", "or", "teh", "there" });
    try expectWords("one $ sign and teh other $ sign", &.{ "one", "sign", "and", "teh", "other", "sign" });
    try expectWords("not over $x lines\nwrng $y", &.{ "not", "over", "lines", "wrng" });
    try expectWords("see https://wrng.test/$x teh$ end", &.{ "see", "teh", "end" });
    // Not finished yet.
    try expectWords("so $\\alpha + \\frac{x}{y}", &.{"so"});
    try expectWords("before\n$$\nwrng + cll", &.{"before"});
    try expectWords("before\n$$ wrng\n\nteh next", &.{ "before", "teh", "next" });
}

test "shortcodes of custom emojis are left out" {
    try expectWords("hi :wrng: and :teh-cll::blobcat: there", &.{ "hi", "and", "there" });
    try expectWords("(:wrng:) good:teh: :cat~1f2e3d4c:! :perchè:fine", &.{ "good", "fine" });
    try expectWords("note: teh thing: here", &.{ "note", "teh", "thing", "here" });
    try expectWords("either:or:neither :teh :: end", &.{ "either", "or", "neither", "teh", "end" });
}

test "many dollar signs take no long search each" {
    var text: [600_000]u8 = undefined;
    for ([_]Text{ "$a ", "$$a ", ":a ", "$a:" }) |part| {
        for (&text, 0..) |*ch, i| ch.* = part[i % part.len];
        for ([_]usize{ Markdown.max_shown, text.len }) |len| {
            var words: spellcheck.Words = .{ .text = text[0..len] };
            const start = std.Io.Clock.awake.now(io);
            while (words.next() != null) {}
            try expect(start.untilNow(io, .awake).toSeconds() < 5);
        }
    }
}

test "any text gives words that are in it, in order" {
    var random: std.Random.DefaultPrng = .init(7);
    const parts = [_]Text{ "teh", " ", "`", "```", "\n", "~~~", "@", "#", "!", ":", "/", "://", "'", "’", "é", "\xff", "\xe2\x80", "🎉", ".", "_", "9", "matrix:", "日", "$", "$$", "\\" };
    var buffer: [512]u8 = undefined;
    for (0..3000) |_| {
        var text: std.ArrayList(u8) = .initBuffer(&buffer);
        for (0..random.random().uintLessThan(usize, 60)) |_| text.appendSliceAssumeCapacity(parts[random.random().uintLessThan(usize, parts.len)]);
        var words: spellcheck.Words = .{ .text = text.items };
        var last: usize = 0;
        while (words.next()) |range| {
            try expect(range.start >= last and range.end > range.start and range.end <= text.items.len);
            try expect(std.unicode.utf8ValidateSlice(text.items[range.start..range.end]));
            last = range.end;
        }
    }
}

test "the dictionary follows the language of the interface, and the region of the system" {
    const Case = struct { i18n.Choice, Text, []const Text };
    for ([_]Case{
        .{ .system, "it_CH", &.{ "it_CH", "it_IT", "it" } },
        .{ .system, "en-GB", &.{ "en_GB", "en_US", "en" } },
        // The interface has no German, but the user writes it.
        .{ .system, "de_AT", &.{ "de_AT", "de" } },
        .{ .it, "en_US", &.{ "it_IT", "it" } },
        .{ .it, "it_CH", &.{ "it_CH", "it_IT", "it" } },
        .{ .en, "en_GB", &.{ "en_GB", "en_US", "en" } },
        .{ .en, "", &.{ "en_US", "en" } },
    }) |case| {
        const language: spellcheck.Language = .choose(case[0], case[1]);
        var buffer: spellcheck.Language.Buffer = undefined;
        const found = language.candidates(&buffer, '_');
        try expectEqual(case[2].len, found.len);
        for (case[2], found) |expected, tag| try expectEqualStrings(expected, tag);
    }
    var buffer: spellcheck.Language.Buffer = undefined;
    try expectEqualStrings("en-GB", spellcheck.Language.choose(.system, "en_GB").candidates(&buffer, '-')[0]);
}

test "the tag of the system has only what a tag may have" {
    const long: [200]u8 = @splat('i');
    for ([_][2]Text{
        .{ "it_IT.UTF-8", "it_IT" }, .{ "de_DE@euro", "de_DE" }, .{ "en-GB", "en-GB" }, .{ "it", "it" },
        .{ "C", "" },                .{ "C.UTF-8", "" },         .{ "POSIX", "" },      .{ "", "" },
        .{ "../../it", "" },         .{ "it\x00", "" },          .{ &long, "" },
    }) |case| try expectEqualStrings(case[1], i18n.cleanTag(case[0]));
}

const guesses = [_]spellcheck.Fake.Entry{
    .{ .word = "teh", .guesses = &.{ "the", "ten", "tea" } },
    .{ .word = "wrold", .guesses = &.{"world"} },
    .{ .word = "zatrix", .guesses = &.{} },
    .{ .word = "perche", .guesses = &.{"perché"} },
    .{ .word = "cittá", .guesses = &.{"città"} },
};

const Fixture = struct {
    app: App,
    fake: spellcheck.Fake,

    fn start(self: *Fixture) !void {
        self.fake = .{ .wrong = &guesses };
        try self.app.start(alice, "{\"users\":{\"" ++ alice ++ "\":100},\"users_default\":0}");
        self.app.state.workspace.side_panel_open = false;
        self.app.state.workspace.spelling.opener = self.fake.opener();
        self.app.frame();
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.fake.release();
    }

    fn spelling(self: *Fixture) *Spellcheck {
        return &self.app.state.workspace.spelling;
    }

    fn draft(self: *Fixture) *ui.TextBuffer {
        return &self.app.state.workspace.drafts.getPtr(room).?.buffer;
    }

    fn typed(self: *Fixture, text: Text) void {
        self.draft().focus();
        self.app.frame();
        self.app.tester.typeText(text);
        self.app.frame();
    }

    fn select(self: *Fixture, anchor: usize, caret: usize) void {
        self.draft().want_selection = .{ anchor, caret };
        self.app.frame();
    }

    fn expectMarked(self: *Fixture, expected: []const Text) !void {
        const text = self.app.tester.ctx.focused_text orelse return error.NoField;
        try expectEqual(expected.len, text.misspellings.len);
        for (expected, text.misspellings) |word, range| try expectEqualStrings(word, text.text[range.start..range.end]);
    }

    fn expectCaret(self: *Fixture, anchor: usize, caret: usize) !void {
        const edit = self.app.tester.ctx.edits.getPtr(self.draft().last_id).?;
        try expectEqual(anchor, edit.anchor);
        try expectEqual(caret, edit.caret);
        try expectEqual(self.draft().last_id, self.app.tester.ctx.focus);
    }

    /// Presses the button with this name for screen readers.
    fn press(self: *Fixture, label: Text) !void {
        const t = &self.app.tester;
        for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) {
            const box = t.ctx.rects.get(item.id).?;
            t.click(box.x + box.w / 2, box.y + box.h / 2);
            self.app.frame();
            return;
        };
        std.debug.print("missing button: {s}\n", .{label});
        return error.Missing;
    }
};

test "a wrong word is marked once it is written, and still frames do not check again" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    f.typed("teh");
    try f.expectMarked(&.{});
    f.typed(" wrold");
    try f.expectMarked(&.{"teh"});
    f.typed(" `teh` ");
    try f.expectMarked(&.{ "teh", "wrold" });

    const scans = f.spelling().scans;
    const checks = f.fake.checks;
    for (0..20) |_| f.app.frame();
    try expectEqual(scans, f.spelling().scans);
    // Words that were seen before are not looked up again.
    f.typed("teh ");
    try expect(f.spelling().scans > scans);
    try expectEqual(checks, f.fake.checks);
    try f.expectMarked(&.{ "teh", "wrold", "teh" });
}

test "a suggestion replaces the word, and the caret and the selection stay where they were" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    f.typed("oh teh wrold! ");
    try expect(!f.app.tester.hasText("Add to dictionary"));

    f.select(8, 8);
    try expect(f.app.tester.hasText("world"));
    try f.press("Replace with world");
    try expectEqualStrings("oh teh world! ", f.draft().text());
    try f.expectCaret(12, 12);
    try expect(!f.app.tester.hasText("Add to dictionary"));

    // Before the word.
    f.select(3, 3);
    try f.press("Replace with ten");
    try expectEqualStrings("oh ten world! ", f.draft().text());
    try f.expectCaret(3, 3);

    // All of the word, as after a double click.
    f.draft().set("oh teh end");
    f.select(3, 6);
    try f.press("Replace with tea");
    try expectEqualStrings("oh tea end", f.draft().text());
    try f.expectCaret(3, 6);
    try f.expectMarked(&.{});
}

test "the keyboard corrects a word, and Escape closes the suggestions first" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    f.typed("teh end");
    f.select(1, 1);
    try expect(f.app.tester.hasText("the"));
    f.app.escape();
    try expect(!f.app.tester.hasText("the"));
    try f.expectCaret(1, 1);
    // It is there again when the caret comes back.
    f.select(7, 7);
    f.select(1, 1);
    try expect(f.app.tester.hasText("the"));

    try expect(f.app.tester.shortcut(.{ .key = '.', .cmd = true }));
    f.app.frame();
    try expect(f.app.tester.ctx.focus != f.draft().last_id);
    try expect(f.app.tester.hasText("the"));
    f.app.escape();
    try f.expectCaret(1, 1);
    _ = f.app.tester.shortcut(.{ .key = '.', .cmd = true });
    f.app.frame();
    f.app.tester.key(.tab);
    f.app.frame();
    f.app.tester.key(.enter);
    f.app.frame();
    try expectEqualStrings("ten end", f.draft().text());
    try f.expectCaret(3, 3);
}

test "the shortcut brings back what Escape closed" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    f.typed("teh end");
    f.select(1, 1);
    f.app.escape();
    try expect(!f.app.tester.hasText("the"));
    _ = f.app.tester.shortcut(.{ .key = '.', .cmd = true });
    f.app.frame();
    try expect(f.app.tester.hasText("the"));
    try expect(f.app.tester.ctx.focus != f.draft().last_id);
    f.app.tester.key(.enter);
    f.app.frame();
    try expectEqualStrings("the end", f.draft().text());

    // Not for a word that is right.
    _ = f.app.tester.shortcut(.{ .key = '.', .cmd = true });
    f.app.frame();
    try expect(!f.app.tester.hasText("Add to dictionary"));
}

test "macOS has its own shortcut, as Cmd+. cancels there" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    f.app.state.os = .macos;
    f.typed("teh end");
    f.select(1, 1);
    _ = f.app.tester.shortcut(.{ .key = '.', .cmd = true });
    f.app.frame();
    try f.expectCaret(1, 1);
    _ = f.app.tester.shortcut(.{ .key = ';', .cmd = true });
    f.app.frame();
    try expect(f.app.tester.ctx.focus != f.draft().last_id);
    f.app.tester.key(.enter);
    f.app.frame();
    try expectEqualStrings("the end", f.draft().text());
}

test "a replacement of another length in bytes keeps the caret and the selection" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    const before = "è perche sì";
    const after = "è perché sì";
    f.typed(before);
    const start = "è ".len;
    // Inside the word, the caret goes to its end.
    f.select(start + 2, start + 2);
    try f.press("Replace with perché");
    try expectEqualStrings(after, f.draft().text());
    try f.expectCaret(start + "perché".len, start + "perché".len);

    f.draft().set(before);
    f.select(start + "perche".len, start);
    try f.press("Replace with perché");
    try expectEqualStrings(after, f.draft().text());
    try f.expectCaret(start + "perché".len, start);

    f.draft().set("cittá è");
    // A word that the caret is at the end of right away counts as not done.
    f.select(0, 0);
    f.select("cittá".len, "cittá".len);
    try f.press("Replace with città");
    try expectEqualStrings("città è", f.draft().text());
    try f.expectCaret("città".len, "città".len);
}

test "an edit has suggestions too" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    const actions = &f.app.state.workspace.message_actions;
    f.typed("teh end");
    f.app.tester.key(.enter);
    try f.app.waitText("teh end");
    for (0..2000) |_| {
        f.app.tester.key(.up);
        f.app.frame();
        if (actions.mode == .edit) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NoEdit;
    try f.expectMarked(&.{"teh"});
    actions.edit_buffer.want_selection = .{ 1, 1 };
    f.app.frame();
    try f.press("Replace with the");
    try expectEqualStrings("the end", actions.edit_buffer.text());
    try expect(actions.mode == .edit);
}

test "a word is ignored until sign-out, or stays in the dictionary" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    f.typed("teh zatrix wrold ");
    f.select(5, 5);
    try expect(f.app.tester.hasText("No suggestions"));
    try f.press("Add to dictionary");
    try f.expectMarked(&.{ "teh", "wrold" });
    try f.expectCaret(5, 5);
    f.select(1, 1);
    try f.press("Ignore");
    try f.expectMarked(&.{"wrold"});
    try expectEqualStrings("teh zatrix wrold ", f.draft().text());

    f.fake.is_full = true;
    f.select(12, 12);
    try f.press("Add to dictionary");
    try expect(f.app.tester.hasText("Could not add the word to the dictionary."));
    try f.expectMarked(&.{"wrold"});

    f.app.state.workspace.resetSession(io, null);
    try expectEqual(0, f.fake.ignored.items.len);
    try expectEqual(1, f.fake.added.items.len);
    // What belongs to this computer is still there.
    try expect(f.spelling().opener != null and f.spelling().verdicts.count() == 0);
}

test "a thread has suggestions too" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    const ws = &f.app.state.workspace;
    try f.app.messageActions();
    try f.app.click("Reply in thread");
    f.app.frame();
    const field = f.app.tester.ctx.focus;
    try expect(field != 0 and field != f.draft().last_id);
    f.app.tester.typeText("teh end");
    f.app.frame();
    try f.expectMarked(&.{"teh"});
    for (0..6) |_| f.app.tester.key(.left);
    f.app.frame();
    try f.press("Replace with the");
    try expectEqualStrings("the end", f.app.tester.ctx.focused_text.?.text);
    try expectEqualStrings("", f.draft().text());
    _ = ws;
}

test "the setting turns it off, and says when there is no dictionary" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    const ws = &f.app.state.workspace;
    const note = "There is no dictionary for your language on this computer, so spelling is not checked.";
    f.typed("teh end");
    try f.expectMarked(&.{"teh"});
    try expect(ws.settings.choices().spellcheck);

    ws.settings.tab = .chat;
    _ = f.app.tester.shortcut(.{ .key = ',', .cmd = true });
    f.app.frame();
    try expect(!f.app.tester.hasText(note));
    try f.app.click("Check spelling");
    try expect(!ws.settings.choices().spellcheck);
    try expectEqual(0, f.fake.open_count);
    f.app.escape();
    f.draft().focus();
    f.app.frame();
    try f.expectMarked(&.{});

    f.fake.is_missing = true;
    _ = f.app.tester.shortcut(.{ .key = ',', .cmd = true });
    f.app.frame();
    try f.app.click("Check spelling");
    try expect(f.app.tester.hasText(note));
    f.app.escape();
    f.draft().focus();
    f.app.frame();
    try f.expectMarked(&.{});

    // Another language asks for another dictionary.
    f.fake.is_missing = false;
    ws.settings.language = .it;
    f.app.frame();
    f.draft().focus();
    f.app.frame();
    try expectEqualStrings("it", f.fake.language.slice());
    try f.expectMarked(&.{"teh"});
    f.select(1, 1);
    try expect(f.app.tester.hasText("Aggiungi al dizionario"));
    try f.press("Sostituisci con the");
}

test "a dictionary that takes long is opened beside the window" {
    var f: Fixture = undefined;
    try f.start();
    defer f.deinit();
    f.spelling().opener.?.is_slow = true;
    f.typed("teh end");
    for (0..2000) |_| {
        f.app.frame();
        if (f.spelling().status() == .available) break;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    f.app.frame();
    try f.expectMarked(&.{"teh"});
}

test "without a dictionary nothing is wrong" {
    const none: spellcheck.SpellChecker = .unavailable;
    try expect(!none.isAvailable() and none.checkWord("teh"));
    try expectEqual(0, (try none.suggestions(std.testing.allocator, "teh", 5)).len);
    try std.testing.expectError(error.Failed, none.addWord("teh"));
    none.ignoreWord("teh");
    none.deinit();
}

test "Enchant checks with a dictionary of the user" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const c = struct {
        extern "c" fn setenv([*:0]const u8, [*:0]const u8, c_int) c_int;
        extern "c" fn unsetenv([*:0]const u8) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "hunspell");
    try tmp.dir.writeFile(io, .{ .sub_path = "hunspell/xx_YY.aff", .data = "SET UTF-8\nTRY aehtdnorw\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hunspell/xx_YY.dic", .data = "4\nthe\nperché\ndon't\nworld\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    // Neither the dictionaries nor the words of whoever runs the tests.
    _ = c.setenv("ENCHANT_CONFIG_DIR", root, 1);
    defer _ = c.unsetenv("ENCHANT_CONFIG_DIR");

    try expect(!spellcheck.open(.choose(.system, "qq_QQ")).isAvailable());
    const checker = spellcheck.open(.choose(.system, "xx_YY"));
    // Neither the library nor its provider for Hunspell has to be there.
    if (!checker.isAvailable()) return error.SkipZigTest;
    defer checker.deinit();
    for ([_]Text{ "the", "The", "perché", "don't", "don’t" }) |word| try expect(checker.checkWord(word));
    for ([_]Text{ "teh", "perche", "zatrix" }) |word| try expect(!checker.checkWord(word));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try checker.suggestions(arena.allocator(), "teh", 5);
    try expect(found.len > 0 and found.len <= 5);
    try expectEqualStrings("the", found[0]);
    checker.ignoreWord("zatrix");
    try expect(checker.checkWord("zatrix"));
    try checker.addWord("teh");
    try expect(checker.checkWord("teh"));

    const again = spellcheck.open(.choose(.system, "xx_YY"));
    defer again.deinit();
    try expect(again.checkWord("teh") and !again.checkWord("zatrix"));
}

test "the dictionary of macOS and Windows knows English" {
    if (builtin.os.tag != .macos and builtin.os.tag != .windows) return error.SkipZigTest;
    // The app has it from NanoUI.
    const com = struct {
        extern "ole32" fn OleInitialize(?*anyopaque) callconv(.winapi) i32;
        extern "ole32" fn OleUninitialize() callconv(.winapi) void;
    };
    const has_com = builtin.os.tag == .windows and com.OleInitialize(null) >= 0;
    defer if (has_com) com.OleUninitialize();
    const checker = spellcheck.open(.choose(.en, ""));
    if (!checker.isAvailable()) return error.SkipZigTest;
    defer checker.deinit();
    try expect(checker.checkWord("house") and !checker.checkWord("hosue"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try checker.suggestions(arena.allocator(), "hosue", 5);
    try expect(found.len > 0 and found.len <= 5);
    checker.ignoreWord("hosue");
    try expect(checker.checkWord("hosue"));
}
