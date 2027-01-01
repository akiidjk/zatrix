//! The languages of the interface. The English text in the source is the key, and `italian.zig` has
//! its translation. A text without one does not compile, so nothing can be missing at run time.
//! Names, Matrix IDs and what the server sends are arguments, never part of a format.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const italian = @import("italian.zig").texts;
const Text = []const u8;

pub const Locale = enum {
    en,
    it,

    /// `source` in this language.
    pub fn t(self: Locale, comptime source: Text) Text {
        return switch (self) {
            .en => source,
            .it => comptime translation(source),
        };
    }

    /// Like `t`, for a format. The compiler checks `args` against each language.
    pub fn fmt(self: Locale, c: *ui.Context, comptime source: Text, args: anytype) Text {
        return switch (self) {
            .en => c.print(source, args),
            .it => c.print(comptime translation(source), args),
        };
    }

    pub fn bufPrint(self: Locale, buffer: []u8, comptime source: Text, args: anytype) std.fmt.BufPrintError![]u8 {
        return switch (self) {
            .en => std.fmt.bufPrint(buffer, source, args),
            .it => std.fmt.bufPrint(buffer, comptime translation(source), args),
        };
    }

    /// The caller owns it.
    pub fn allocPrint(self: Locale, allocator: std.mem.Allocator, comptime source: Text, args: anytype) std.mem.Allocator.Error![]u8 {
        return switch (self) {
            .en => std.fmt.allocPrint(allocator, source, args),
            .it => std.fmt.allocPrint(allocator, comptime translation(source), args),
        };
    }

    pub fn of(self: Locale, entry: Entry) Text {
        return switch (self) {
            .en => entry.source,
            .it => entry.italian,
        };
    }

    /// The translation of a text that went through `mark`. Any other one stays as it is.
    pub fn tr(self: Locale, marked: Text) Text {
        if (self == .en) return marked;
        for (all) |entry| if (std.mem.eql(u8, entry.source, marked)) return entry.italian;
        return marked;
    }
};

/// What the user chose.
pub const Choice = enum {
    system,
    en,
    it,

    pub fn resolve(self: Choice, system: Locale) Locale {
        return switch (self) {
            .system => system,
            .en => .en,
            .it => .it,
        };
    }
};

/// For a text that is kept where the language is not known, until `Locale.tr` shows it.
pub fn mark(comptime source: Text) Text {
    _ = comptime translation(source);
    return source;
}

/// The text in all languages, for where `mark` would have to look it up too often.
pub fn both(comptime source: Text) Entry {
    return .{ .source = source, .italian = comptime translation(source) };
}

fn translation(comptime source: Text) Text {
    if (source.len == 0) return source;
    if (!@hasField(@TypeOf(italian), source)) @compileError("no Italian text in src/italian.zig for: " ++ source);
    return @field(italian, source);
}

pub const Entry = struct { source: Text, italian: Text };

pub const all: []const Entry = blk: {
    @setEvalBranchQuota(100_000);
    const names = std.meta.fieldNames(@TypeOf(italian));
    var entries: [names.len]Entry = undefined;
    for (&entries, names) |*entry, name| entry.* = .{ .source = name, .italian = @field(italian, name) };
    const done = entries;
    break :blk &done;
};

/// The language of a POSIX locale such as `it_IT.UTF-8`, or of a BCP 47 tag such as `it-CH`. Null for
/// one that has no translation, `C` and anything that is no locale.
pub fn parseLocaleTag(tag: Text) ?Locale {
    const end = std.mem.findAny(u8, tag, "_-.@") orelse tag.len;
    inline for (comptime std.enums.values(Locale)) |locale| {
        if (std.ascii.eqlIgnoreCase(tag[0..end], @tagName(locale))) return locale;
    }
    return null;
}

/// A tag has letters, digits and what joins them. It becomes a part of file names elsewhere.
pub const max_tag = 35;

/// The tag in the name of a POSIX locale, as `it_IT` of `it_IT.UTF-8`, or a BCP 47 tag as it is. Empty
/// for `C`, which is no language, and for anything that is no tag.
pub fn cleanTag(name: Text) Text {
    const tag = name[0 .. std.mem.findAny(u8, name, ".@") orelse name.len];
    if (tag.len < 2 or tag.len > max_tag or std.mem.eql(u8, tag, "POSIX")) return "";
    for (tag) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return "";
    return tag;
}

/// The tag of the system with its region, also of a language that the interface does not have. Empty
/// if the system does not say.
pub fn detectSystemTag(environ: *const std.process.Environ.Map, buffer: *[max_tag]u8) Text {
    var name: [windows.max_name * 3]u8 = undefined;
    const tag = cleanTag(if (builtin.os.tag == .windows) windows.localeName(&name) else variable(environ));
    @memcpy(buffer[0..tag.len], tag);
    return buffer[0..tag.len];
}

/// The language of the system: on Windows the one of the user, elsewhere the first of the variables
/// that POSIX names for messages. English if there is no translation.
pub fn detectSystemLocale(environ: *const std.process.Environ.Map) Locale {
    if (builtin.os.tag == .windows) {
        var name: [windows.max_name * 3]u8 = undefined;
        const tag = windows.localeName(&name);
        if (tag.len > 0) return parseLocaleTag(tag) orelse .en;
    }
    return fromVariables(environ);
}

pub fn fromVariables(environ: *const std.process.Environ.Map) Locale {
    return parseLocaleTag(variable(environ)) orelse .en;
}

fn variable(environ: *const std.process.Environ.Map) Text {
    for ([_]Text{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
        const value = environ.get(name) orelse continue;
        // An empty one counts as not set, and any other one hides those after it.
        if (value.len > 0) return value;
    }
    return "";
}

const windows = struct {
    /// LOCALE_NAME_MAX_LENGTH, with the zero at the end.
    const max_name = 85;

    extern "kernel32" fn GetUserDefaultLocaleName(name: [*]u16, len: c_int) callconv(.winapi) c_int;

    fn localeName(out: *[max_name * 3]u8) Text {
        var wide: [max_name]u16 = undefined;
        const len = GetUserDefaultLocaleName(&wide, wide.len);
        if (len <= 1) return "";
        return out[0..std.unicode.wtf16LeToWtf8(out, wide[0..@intCast(len - 1)])];
    }
};
