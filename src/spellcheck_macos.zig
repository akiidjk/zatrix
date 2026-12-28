//! The dictionaries of macOS, through NSSpellChecker, which AppKit has. Only for the main thread.
//! The words that the user adds are those of the system. The strings that it gets are immutable and are
//! released without being zeroed.
const std = @import("std");
const spellcheck = @import("spellcheck.zig");
const objc = @import("nanoui").objc;
const Object = objc.Object;
const SpellChecker = spellcheck.SpellChecker;
const gpa = std.heap.c_allocator;
const Text = []const u8;

const Range = extern struct { location: usize, length: usize };

const Checker = struct {
    shared: Object,
    /// Null for the one that the user chose in the system.
    language: ?Object,
    /// Ignored words belong to it.
    tag: objc.NSInteger,
};

const vtable: SpellChecker.VTable = .{ .check = check, .suggest = suggest, .add = add, .ignore = ignore, .deinit = close };

pub fn open(language: spellcheck.Language) SpellChecker {
    const pool: objc.Pool = .push();
    defer pool.pop();
    const class = objc.classOpt("NSSpellChecker") orelse return .unavailable;
    const shared = objc.msg(?Object, class, "sharedSpellChecker", .{}) orelse return .unavailable;
    const chosen: ?Object = if (language.len == 0) null else blk: {
        const known = objc.msg(?Object, shared, "availableLanguages", .{}) orelse return .unavailable;
        var buffer: spellcheck.Language.Buffer = undefined;
        for (language.candidates(&buffer, '_')) |tag| {
            const name = objc.nsString(tag);
            if (objc.msg(objc.BOOL, known, "containsObject:", .{name})) break :blk name;
        }
        return .unavailable;
    };
    const self = gpa.create(Checker) catch return .unavailable;
    self.* = .{
        .shared = shared,
        .language = if (chosen) |name| objc.retain(name) else null,
        .tag = objc.msg(objc.NSInteger, class, "uniqueSpellDocumentTag", .{}),
    };
    return .{ .ctx = self, .vtable = &vtable };
}

fn of(ctx: *anyopaque) *Checker {
    return @ptrCast(@alignCast(ctx));
}

fn check(ctx: *anyopaque, word: Text) bool {
    const self = of(ctx);
    const pool: objc.Pool = .push();
    defer pool.pop();
    const count: ?*objc.NSInteger = null;
    const wrong = objc.msg(Range, self.shared, "checkSpellingOfString:startingAt:language:wrap:inSpellDocumentWithTag:wordCount:", .{
        objc.nsString(word), @as(objc.NSInteger, 0), self.language, objc.NO, self.tag, count,
    });
    return wrong.length == 0;
}

fn suggest(ctx: *anyopaque, a: std.mem.Allocator, word: Text, max: usize) error{OutOfMemory}![]const Text {
    const self = of(ctx);
    const pool: objc.Pool = .push();
    defer pool.pop();
    const text = objc.nsString(word);
    const whole: Range = .{ .location = 0, .length = objc.msg(objc.NSUInteger, text, "length", .{}) };
    const list = objc.msg(?Object, self.shared, "guessesForWordRange:inString:language:inSpellDocumentWithTag:", .{ whole, text, self.language, self.tag }) orelse return &.{};
    const out = try a.alloc(Text, @min(max, objc.msg(objc.NSUInteger, list, "count", .{})));
    for (out, 0..) |*guess, i| guess.* = try a.dupe(u8, objc.fromNSString(objc.msg(?Object, list, "objectAtIndex:", .{@as(objc.NSUInteger, i)})));
    return out;
}

fn add(ctx: *anyopaque, word: Text) error{Failed}!void {
    const self = of(ctx);
    const pool: objc.Pool = .push();
    defer pool.pop();
    const text = objc.nsString(word);
    objc.msg(void, self.shared, "learnWord:", .{text});
    if (!objc.msg(objc.BOOL, self.shared, "hasLearnedWord:", .{text})) return error.Failed;
}

fn ignore(ctx: *anyopaque, word: Text) void {
    const self = of(ctx);
    const pool: objc.Pool = .push();
    defer pool.pop();
    objc.msg(void, self.shared, "ignoreWord:inSpellDocumentWithTag:", .{ objc.nsString(word), self.tag });
}

fn close(ctx: *anyopaque) void {
    const self = of(ctx);
    const pool: objc.Pool = .push();
    defer pool.pop();
    objc.msg(void, self.shared, "closeSpellDocumentWithTag:", .{self.tag});
    if (self.language) |name| objc.release(name);
    gpa.destroy(self);
}
