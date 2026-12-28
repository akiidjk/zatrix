//! Spelling: which parts of a message are words, and the dictionaries of the system that know them.
//!
//! A dictionary gets single words and never a message. Nothing here logs, and only `addWord` writes to
//! the disk: the one word, to the dictionary that the user has in the system for all programs.
const std = @import("std");
const builtin = @import("builtin");
const i18n = @import("i18n.zig");
const Markdown = @import("client/Markdown.zig");
const Macos = @import("spellcheck_macos.zig");
const Windows = @import("spellcheck_windows.zig");
pub const ByteRange = @import("nanoui").ui.text_spell.ByteRange;
const Allocator = std.mem.Allocator;
const Text = []const u8;

/// Longer ones are no words of a language, and cost a dictionary much time.
pub const max_word = 100;

/// A dictionary in one language. Not for two threads at once.
pub const SpellChecker = struct {
    ctx: *anyopaque = undefined,
    vtable: ?*const VTable = null,

    pub const VTable = struct {
        check: *const fn (ctx: *anyopaque, word: Text) bool,
        suggest: *const fn (ctx: *anyopaque, a: Allocator, word: Text, max: usize) error{OutOfMemory}![]const Text,
        add: *const fn (ctx: *anyopaque, word: Text) error{Failed}!void,
        ignore: *const fn (ctx: *anyopaque, word: Text) void,
        deinit: *const fn (ctx: *anyopaque) void,
    };

    pub const unavailable: SpellChecker = .{};

    pub fn isAvailable(self: SpellChecker) bool {
        return self.vtable != null;
    }

    /// Whether the word is right. Also if the dictionary cannot tell.
    pub fn checkWord(self: SpellChecker, word: Text) bool {
        return if (self.vtable) |vtable| vtable.check(self.ctx, word) else true;
    }

    /// At most `max`, the best ones first. They belong to `a`, an arena.
    pub fn suggestions(self: SpellChecker, a: Allocator, word: Text, max: usize) error{OutOfMemory}![]const Text {
        return if (self.vtable) |vtable| vtable.suggest(self.ctx, a, word, max) else &.{};
    }

    /// Adds the word to the dictionary of the user, which other programs use too.
    pub fn addWord(self: SpellChecker, word: Text) error{Failed}!void {
        return if (self.vtable) |vtable| vtable.add(self.ctx, word) else error.Failed;
    }

    /// The word is right until `deinit`.
    pub fn ignoreWord(self: SpellChecker, word: Text) void {
        if (self.vtable) |vtable| vtable.ignore(self.ctx, word);
    }

    pub fn deinit(self: SpellChecker) void {
        if (self.vtable) |vtable| vtable.deinit(self.ctx);
    }
};

/// Opens dictionaries, those of the system or of a test.
pub const Opener = struct {
    ctx: ?*anyopaque = null,
    open: *const fn (ctx: ?*anyopaque, language: Language) SpellChecker,
    /// Reads a large file, so it must not run on the UI thread. The others have to.
    is_slow: bool = false,
};

pub const system: Opener = .{ .open = openSystem, .is_slow = builtin.os.tag == .linux };

fn openSystem(_: ?*anyopaque, language: Language) SpellChecker {
    return open(language);
}

/// `unavailable` without the library or a dictionary for the language.
pub fn open(language: Language) SpellChecker {
    return switch (builtin.os.tag) {
        .linux => Enchant.open(language),
        .macos => Macos.open(language),
        .windows => Windows.open(language),
        else => .unavailable,
    };
}

/// The tag of a language, maybe with a region. Empty for the one that the system chooses.
pub const Language = struct {
    bytes: [i18n.max_tag]u8 = @splat(0),
    len: u8 = 0,

    /// Tags end with a zero.
    pub const Buffer = struct { bytes: [3][i18n.max_tag + 1]u8, tags: [3][:0]const u8 };

    /// `tag` is the one of the system. It counts for its region even if the user chose the language.
    pub fn choose(choice: i18n.Choice, tag: Text) Language {
        const chosen: Text = switch (choice) {
            .system => tag,
            .en, .it => if (i18n.parseLocaleTag(tag)) |locale| (if (locale == choice.resolve(.en)) tag else @tagName(choice)) else @tagName(choice),
        };
        var self: Language = .{ .len = @intCast(@min(chosen.len, i18n.max_tag)) };
        @memcpy(self.bytes[0..self.len], chosen[0..self.len]);
        return self;
    }

    pub fn slice(self: *const Language) Text {
        return self.bytes[0..self.len];
    }

    /// The tags to ask for, in this order: the tag itself, the usual region of the languages that the
    /// interface has, and the language alone. `separator` comes before the region.
    pub fn candidates(self: Language, out: *Buffer, separator: u8) []const [:0]const u8 {
        const tag = if (self.len > 0) self.slice() else "en";
        const language = tag[0 .. std.mem.findAny(u8, tag, "_-") orelse tag.len];
        const usual: Text = if (std.ascii.eqlIgnoreCase(language, "en")) "en_US" else if (std.ascii.eqlIgnoreCase(language, "it")) "it_IT" else "";
        var count: usize = 0;
        // A bare language comes last, as it leaves the region to chance.
        for ([_]Text{ if (language.len < tag.len) tag else "", usual, language }) |next| {
            if (next.len == 0) continue;
            const bytes = &out.bytes[count];
            @memcpy(bytes[0..next.len], next);
            bytes[next.len] = 0;
            for (bytes[0..next.len]) |*ch| if (ch.* == '_' or ch.* == '-') {
                ch.* = separator;
            };
            for (out.tags[0..count]) |known| {
                if (std.mem.eql(u8, known, bytes[0..next.len])) break;
            } else {
                out.tags[count] = bytes[0..next.len :0];
                count += 1;
            }
        }
        return out.tags[0..count];
    }
};

/// Goes through the words of a message that a dictionary can know: no addresses, Matrix identifiers,
/// commands, code, formulas, shortcodes of emojis, names of files or anything with a digit.
pub const Words = struct {
    text: Text,
    at: usize = 0,
    /// Up to here, there are words. What follows up to `chunk_end` is an address.
    prose_end: usize = 0,
    chunk_end: usize = 0,
    /// Up to here, no dollar sign ends a formula, so none is looked for again.
    no_formula: usize = 0,

    const space = " \t\r\n";

    pub fn next(self: *Words) ?ByteRange {
        while (true) {
            while (self.at < self.prose_end) if (self.word()) |range| return range;
            self.at = @max(self.at, self.chunk_end);
            if (self.at >= self.text.len) return null;
            self.advance();
        }
    }

    /// Skips white space, code, a formula or a shortcode, or finds the next chunk without either.
    fn advance(self: *Words) void {
        const text = self.text;
        if (self.at == 0 or text[self.at - 1] == '\n') if (fenceEnd(text, self.at)) |end| {
            self.at = end;
            return;
        };
        const ch = text[self.at];
        if (std.mem.findScalar(u8, space, ch) != null) {
            self.at += 1;
        } else if (ch == '`') {
            self.at = codeEnd(text, self.at);
        } else if (self.objectEnd(self.at)) |end| {
            self.at = end;
        } else {
            self.chunk_end = std.mem.findAnyPos(u8, text, self.at, space ++ "`") orelse text.len;
            self.prose_end = self.at + proseLen(text[self.at..self.chunk_end]);
            // One that begins within the chunk ends it.
            for (self.at + 1..@min(self.prose_end + 1, self.chunk_end)) |i| if (self.objectEnd(i) != null) {
                self.prose_end = i;
                self.chunk_end = i;
                break;
            };
        }
    }

    fn objectEnd(self: *Words, at: usize) ?usize {
        return switch (self.text[at]) {
            '$' => self.formulaEnd(at),
            ':' => shortcodeEnd(self.text, at),
            else => null,
        };
    }

    /// Where the formula ends that begins at `at`, by the rules of `Markdown.author`.
    fn formulaEnd(self: *Words, at: usize) ?usize {
        const text = self.text;
        // A longer text is sent without formulas, and would take long here.
        if (text.len > Markdown.max_shown or at > 0 and text[at - 1] == '\\') return null;
        const line_end = at + lineAt(text, at).len;
        const line = text[at..line_end];
        if (std.mem.startsWith(u8, line, "$$")) {
            if (std.mem.find(u8, line[2..], "$$")) |len| return if (std.mem.trim(u8, line[2..][0..len], " ").len > 0) at + 2 + len + 2 else null;
            const line_start = if (std.mem.findScalarLast(u8, text[0..at], '\n')) |last| last + 1 else 0;
            if (std.mem.trim(u8, text[line_start..at], " ").len > 0) return null;
            if (line_end < text.len) if (Markdown.closingMath(text[line_end + 1 ..])) |len| return line_end + 1 + len + 2;
            // Still being written.
            return std.mem.findPos(u8, text, at, "\n\n") orelse text.len;
        }
        if (line.len < 3 or line[1] == ' ' or at < self.no_formula or isEventId(line[1..])) return null;
        const end = Markdown.closingDollar(line, 1) orelse {
            self.no_formula = line_end;
            return null;
        };
        return at + end + 1;
    }

    /// Moves over one word, or over one character that is in none.
    fn word(self: *Words) ?ByteRange {
        const text = self.text[0..self.prose_end];
        var start = self.at;
        var letters: usize = 0;
        var is_name = false;
        while (self.at < text.len) {
            const point = decode(text[self.at..]);
            const after = self.at + point.len;
            if (isLetter(point.value)) {
                // An accent of its own belongs to the letter before it.
                if (point.value < 0x300 or point.value > 0x36f) letters += 1;
            } else if (point.value < 0x80 and (std.ascii.isDigit(@intCast(point.value)) or point.value == '_')) {
                // Emphasis can have underscores around it.
                if (point.value != '_') is_name = true;
            } else {
                // What joins two parts of a word, or of a name.
                const joins = point.value == '\'' or point.value == '’' or point.value == '.';
                if (!joins or self.at == start or after >= text.len or !isPart(decode(text[after..]).value)) break;
                if (point.value == '.') is_name = true;
            }
            self.at = after;
        }
        // A command of LaTeX, in a formula that is still being written.
        if (self.at == start and text[start] == '\\') {
            self.at += 1;
            while (self.at < text.len and std.ascii.isAlphabetic(text[self.at])) self.at += 1;
            return null;
        }
        if (self.at == start) {
            self.at += decode(text[start..]).len;
            return null;
        }
        var end = self.at;
        while (start < end and text[start] == '_') start += 1;
        while (end > start and text[end - 1] == '_') end -= 1;
        if (is_name or letters < 2 or end - start > max_word or std.mem.findScalar(u8, text[start..end], '_') != null) return null;
        return .{ .start = start, .end = end };
    }

    fn isPart(point: u21) bool {
        return isLetter(point) or point < 0x80 and (std.ascii.isDigit(@intCast(point)) or point == '_');
    }
};

const Point = struct { value: u21, len: usize };

/// A byte that is no UTF-8 is a character of its own, and no letter.
fn decode(text: Text) Point {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return .{ .value = 0, .len = 1 };
    if (len > text.len) return .{ .value = 0, .len = 1 };
    return .{ .value = std.unicode.utf8Decode(text[0..len]) catch return .{ .value = 0, .len = 1 }, .len = len };
}

/// Letters and accents of scripts that have spaces between words.
/// ponytail: whole blocks without most of their punctuation. A table of Unicode would be exact.
fn isLetter(point: u21) bool {
    return switch (point) {
        'a'...'z', 'A'...'Z', 0xaa, 0xb5, 0xba => true,
        0xd7, 0xf7, 0x37e, 0x387, 0x55a...0x55f, 0x589, 0x58a, 0x5be, 0x5c0, 0x5c3, 0x600...0x60f, 0x61b...0x61f, 0x660...0x66d, 0x6d4, 0x6f0...0x6f9, 0x964...0x96f => false,
        // Thai, Lao, Tibetan, Burmese and Khmer.
        0xe00...0xfff, 0x1000...0x109f, 0x1780...0x17ff => false,
        0xc0...0xd6, 0xd8...0xf6, 0xf8...0x37d, 0x37f...0x386, 0x388...0x559, 0x560...0x588, 0x58b...0x5bd, 0x5bf, 0x5c1, 0x5c2, 0x5c4...0x5ff, 0x610...0x61a, 0x620...0x65f, 0x66e...0x6d3, 0x6d5...0x6ef, 0x6fa...0x963, 0x970...0xdff, 0x10a0...0x177f, 0x1800...0x1fff => true,
        0x2c00...0x2dff, 0xa640...0xabff, 0xac00...0xd7af => true,
        else => false,
    };
}

/// How much of a chunk without spaces is text, before an address or an identifier in it.
fn proseLen(chunk: Text) usize {
    // A command, or a path.
    if (chunk[0] == '/') return 0;
    for (chunk, 0..) |ch, i| {
        const rest = chunk[i..];
        if (ch == '@' or std.mem.startsWith(u8, rest, "://")) {
            // With the scheme, or the name of a mail address.
            var start = i;
            while (start > 0 and (std.ascii.isAlphanumeric(chunk[start - 1]) or std.mem.findScalar(u8, "._+-%=", chunk[start - 1]) != null)) start -= 1;
            return start;
        }
        if (i > 0 and std.ascii.isAlphanumeric(chunk[i - 1])) continue;
        switch (ch) {
            // `$` begins the ID of an event.
            '#', '$' => if (rest.len > 1) return i,
            // The ID of a room can have no server, and is long then.
            '!' => if (rest.len > 1 and std.ascii.isAlphanumeric(rest[1]) and (rest.len > 30 or std.mem.findScalar(u8, rest, ':') != null)) return i,
            else => for ([_]Text{ "matrix:", "mailto:", "www." }) |prefix| {
                if (rest.len > prefix.len and std.ascii.startsWithIgnoreCase(rest, prefix)) return i;
            },
        }
    }
    return chunk.len;
}

/// Where the `:shortcode:` ends that begins at `at`, whether or not there is such an emoji.
fn shortcodeEnd(text: Text, at: usize) ?usize {
    // `Emotes` takes none that is longer than 100, and may add a part of 9.
    const rest = text[at + 1 .. @min(text.len, at + 111)];
    const len = std.mem.findAny(u8, rest, ": \t\r\n`/") orelse return null;
    if (len == 0 or rest[len] != ':') return null;
    const end = at + 1 + len + 1;
    // Colons between words, or a time.
    const is_between = at > 0 and end < text.len and std.ascii.isAlphanumeric(text[at - 1]) and std.ascii.isAlphanumeric(text[end]);
    return if (is_between) null else end;
}

/// The part of an event ID behind its `$`, in rooms that name the server in it.
fn isEventId(text: Text) bool {
    const colon = std.mem.findScalar(u8, text[0..@min(text.len, 255)], ':') orelse return false;
    for (text[0..colon]) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_.=+/", ch) == null) return false;
    return colon > 0 and colon + 1 < text.len and std.ascii.isAlphanumeric(text[colon + 1]);
}

/// Where the code ends that the backticks at `at` begin, or these end if they begin none.
fn codeEnd(text: Text, at: usize) usize {
    const begin = std.mem.findNonePos(u8, text, at, "`") orelse return text.len;
    // It does not go on in another paragraph.
    const limit = std.mem.findPos(u8, text, begin, "\n\n") orelse text.len;
    var from = begin;
    while (std.mem.findScalarPos(u8, text[0..limit], from, '`')) |tick| {
        from = std.mem.findNonePos(u8, text[0..limit], tick, "`") orelse limit;
        if (from - tick == begin - at) return from;
    }
    return begin;
}

/// Where the block of code ends that begins with the line at `at`, or null if none does.
fn fenceEnd(text: Text, at: usize) ?usize {
    const first = fence(lineAt(text, at)) orelse return null;
    if (first.mark == '`' and std.mem.findScalar(u8, first.rest, '`') != null) return null;
    var line = at;
    while (std.mem.findScalarPos(u8, text, line, '\n')) |end| {
        line = end + 1;
        const last = fence(lineAt(text, line)) orelse continue;
        if (last.mark == first.mark and last.len >= first.len and std.mem.trim(u8, last.rest, " \t\r").len == 0) return line + lineAt(text, line).len;
    }
    return text.len;
}

fn lineAt(text: Text, at: usize) Text {
    return text[at .. std.mem.findScalarPos(u8, text, at, '\n') orelse text.len];
}

fn fence(line: Text) ?struct { mark: u8, len: usize, rest: Text } {
    const indented = std.mem.trimStart(u8, line, " ");
    if (line.len - indented.len > 3 or indented.len < 3 or indented[0] != '`' and indented[0] != '~') return null;
    const len = std.mem.findNone(u8, indented, indented[0..1]) orelse indented.len;
    return if (len < 3) null else .{ .mark = indented[0], .len = len, .rest = indented[len..] };
}

/// Enchant 2, loaded at runtime, which finds the dictionaries of Hunspell, Aspell and others. The words
/// of the user are in its own folder.
const Enchant = struct {
    api: *const Api,
    broker: *anyopaque,
    dictionary: *anyopaque,

    const gpa = std.heap.c_allocator;
    const Broker = *anyopaque;
    const Dictionary = *anyopaque;

    const Api = struct {
        enchant_broker_init: *const fn () callconv(.c) ?Broker,
        enchant_broker_free: *const fn (Broker) callconv(.c) void,
        enchant_broker_request_dict: *const fn (Broker, [*:0]const u8) callconv(.c) ?Dictionary,
        enchant_broker_free_dict: *const fn (Broker, Dictionary) callconv(.c) void,
        enchant_dict_check: *const fn (Dictionary, [*]const u8, isize) callconv(.c) c_int,
        enchant_dict_suggest: *const fn (Dictionary, [*]const u8, isize, *usize) callconv(.c) ?[*]const [*:0]const u8,
        enchant_dict_free_string_list: *const fn (Dictionary, [*]const [*:0]const u8) callconv(.c) void,
        enchant_dict_add: *const fn (Dictionary, [*]const u8, isize) callconv(.c) void,
        enchant_dict_add_to_session: *const fn (Dictionary, [*]const u8, isize) callconv(.c) void,
        enchant_dict_get_error: *const fn (Dictionary) callconv(.c) ?[*:0]const u8,
    };

    const vtable: SpellChecker.VTable = .{ .check = check, .suggest = suggest, .add = add, .ignore = ignore, .deinit = close };

    var mutex: std.atomic.Mutex = .unlocked;
    /// Of the library, once it was found. It stays loaded, as GLib does not come out again.
    var loaded: ?Api = null;

    fn load() ?*const Api {
        // One job opens dictionaries, so nobody waits here in the app.
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
        defer mutex.unlock();
        if (loaded == null) {
            const library = std.c.dlopen("libenchant-2.so.2", .{ .LAZY = true }) orelse return null;
            var api: Api = undefined;
            inline for (comptime std.meta.fieldNames(Api)) |name| {
                @field(api, name) = @ptrCast(@alignCast(std.c.dlsym(library, name) orelse return null));
            }
            loaded = api;
        }
        return &loaded.?;
    }

    fn open(language: Language) SpellChecker {
        const api = load() orelse return .unavailable;
        const broker = api.enchant_broker_init() orelse return .unavailable;
        var buffer: Language.Buffer = undefined;
        for (language.candidates(&buffer, '_')) |tag| {
            const dictionary = api.enchant_broker_request_dict(broker, tag) orelse continue;
            const self = gpa.create(Enchant) catch {
                api.enchant_broker_free_dict(broker, dictionary);
                break;
            };
            self.* = .{ .api = api, .broker = broker, .dictionary = dictionary };
            return .{ .ctx = self, .vtable = &vtable };
        }
        api.enchant_broker_free(broker);
        return .unavailable;
    }

    fn of(ctx: *anyopaque) *Enchant {
        return @ptrCast(@alignCast(ctx));
    }

    fn check(ctx: *anyopaque, word: Text) bool {
        const self = of(ctx);
        var buffer: [max_word]u8 = undefined;
        const plain = straighten(word, &buffer);
        // Negative for a failure.
        return self.api.enchant_dict_check(self.dictionary, plain.ptr, @intCast(plain.len)) <= 0;
    }

    fn suggest(ctx: *anyopaque, a: Allocator, word: Text, max: usize) error{OutOfMemory}![]const Text {
        const self = of(ctx);
        var buffer: [max_word]u8 = undefined;
        const plain = straighten(word, &buffer);
        var count: usize = 0;
        const list = self.api.enchant_dict_suggest(self.dictionary, plain.ptr, @intCast(plain.len), &count) orelse return &.{};
        defer self.api.enchant_dict_free_string_list(self.dictionary, list);
        var out: std.ArrayList(Text) = .empty;
        for (list[0..count]) |item| {
            if (out.items.len == max) break;
            const text = std.mem.span(item);
            if (std.unicode.utf8ValidateSlice(text)) try out.append(a, try a.dupe(u8, text));
        }
        return out.items;
    }

    fn add(ctx: *anyopaque, word: Text) error{Failed}!void {
        const self = of(ctx);
        var buffer: [max_word]u8 = undefined;
        const plain = straighten(word, &buffer);
        self.api.enchant_dict_add(self.dictionary, plain.ptr, @intCast(plain.len));
        if (self.api.enchant_dict_get_error(self.dictionary) != null) return error.Failed;
    }

    fn ignore(ctx: *anyopaque, word: Text) void {
        const self = of(ctx);
        var buffer: [max_word]u8 = undefined;
        const plain = straighten(word, &buffer);
        self.api.enchant_dict_add_to_session(self.dictionary, plain.ptr, @intCast(plain.len));
    }

    fn close(ctx: *anyopaque) void {
        const self = of(ctx);
        self.api.enchant_broker_free_dict(self.broker, self.dictionary);
        self.api.enchant_broker_free(self.broker);
        gpa.destroy(self);
    }

    /// Many dictionaries know only the straight apostrophe.
    fn straighten(word: Text, buffer: *[max_word]u8) Text {
        if (word.len > buffer.len) return word;
        const count = std.mem.replace(u8, word, "’", "'", buffer);
        return buffer[0 .. word.len - count * ("’".len - 1)];
    }
};

/// Knows a few wrong words, and takes all others for right.
pub const Fake = struct {
    wrong: []const Entry,
    added: std.ArrayList(Text) = .empty,
    ignored: std.ArrayList(Text) = .empty,
    language: Language = .{},
    checks: usize = 0,
    /// Opened and not closed again.
    open_count: usize = 0,
    /// There is no dictionary.
    is_missing: bool = false,
    /// Takes no more words.
    is_full: bool = false,

    const gpa = std.heap.c_allocator;
    pub const Entry = struct { word: Text, guesses: []const Text };
    const vtable: SpellChecker.VTable = .{ .check = check, .suggest = suggest, .add = add, .ignore = ignore, .deinit = close };

    pub fn opener(self: *Fake) Opener {
        return .{ .ctx = self, .open = openFake };
    }

    /// Frees what `SpellChecker.deinit` keeps, as a dictionary of the system does.
    pub fn release(self: *Fake) void {
        clear(&self.ignored);
        clear(&self.added);
        self.ignored.deinit(gpa);
        self.added.deinit(gpa);
    }

    fn clear(list: *std.ArrayList(Text)) void {
        for (list.items) |word| gpa.free(word);
        list.clearRetainingCapacity();
    }

    fn openFake(ctx: ?*anyopaque, language: Language) SpellChecker {
        const self = of(ctx.?);
        self.language = language;
        if (self.is_missing) return .unavailable;
        self.open_count += 1;
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn of(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }

    fn check(ctx: *anyopaque, word: Text) bool {
        const self = of(ctx);
        self.checks += 1;
        for ([_][]const Text{ self.added.items, self.ignored.items }) |list| for (list) |known| if (std.mem.eql(u8, known, word)) return true;
        return for (self.wrong) |entry| {
            if (std.mem.eql(u8, entry.word, word)) break false;
        } else true;
    }

    fn suggest(ctx: *anyopaque, a: Allocator, word: Text, max: usize) error{OutOfMemory}![]const Text {
        for (of(ctx).wrong) |entry| if (std.mem.eql(u8, entry.word, word)) return a.dupe(Text, entry.guesses[0..@min(max, entry.guesses.len)]);
        return &.{};
    }

    fn add(ctx: *anyopaque, word: Text) error{Failed}!void {
        const self = of(ctx);
        if (self.is_full) return error.Failed;
        keep(&self.added, word) catch return error.Failed;
    }

    fn ignore(ctx: *anyopaque, word: Text) void {
        keep(&of(ctx).ignored, word) catch {};
    }

    fn keep(list: *std.ArrayList(Text), word: Text) !void {
        const copy = try gpa.dupe(u8, word);
        errdefer gpa.free(copy);
        try list.append(gpa, copy);
    }

    fn close(ctx: *anyopaque) void {
        const self = of(ctx);
        clear(&self.ignored);
        self.open_count -= 1;
    }
};
