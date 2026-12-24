//! Finds the parts of source code that get a colour. A simple lexer for many languages, which knows
//! words and quotes but no grammar.
const std = @import("std");
const Text = []const u8;

pub const Kind = enum { comment, string, number, keyword, function, removed };
pub const Token = struct { start: usize, end: usize, kind: Kind };

/// The code is looked at in every frame, so what comes after them has no colour.
const max_tokens = 1500;

const Words = std.StaticStringMap(void);
const Language = struct {
    names: []const Text,
    keywords: Words,
    /// They start a comment up to the end of the line.
    line: []const Text = &.{"//"},
    block: ?[2]Text = .{ "/*", "*/" },
    /// Quotes that end on their line.
    quotes: Text = "\"'",
    /// Quotes that can go over lines.
    long: Text = "",
    /// Quotes in which a backslash escapes nothing.
    verbatim: Text = "",
    /// `"""` and, if it is a quote, `'''` go over lines.
    triple: bool = false,
    /// `'` is around one character. Otherwise it is something else, such as a lifetime.
    chars: bool = false,
    /// Starts a string up to the end of the line.
    raw: ?Text = null,
    /// Keywords in any case.
    any_case: bool = false,
};

fn words(comptime text: Text) Words {
    @setEvalBranchQuota(100_000);
    comptime var entries: []const struct { Text } = &.{};
    comptime var it = std.mem.tokenizeScalar(u8, text, ' ');
    inline while (comptime it.next()) |word| entries = entries ++ .{.{word}};
    return .initComptime(entries);
}

const c_words = "auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while bool true false NULL nullptr #include #define #undef #ifdef #ifndef #if #elif #else #endif #pragma #error ";
const java_words = "abstract break case catch class continue default do else enum extends final finally for if implements import instanceof interface new null package private protected public return static super switch this throw throws true false try var void while boolean byte char double float int long short ";
const js_words = "async await break case catch class const continue debugger default delete do else export extends false finally for from function get if import in instanceof let new null of return set static super switch this throw true try typeof undefined var void while with yield ";
const sh_words = "alias break case cd continue do done echo elif else esac eval exec exit export fi for function if in local read readonly return select set shift source sudo then trap unset until while FROM RUN CMD COPY ADD ENV ARG WORKDIR ENTRYPOINT EXPOSE VOLUME USER LABEL AS";
const css_words = "@media @import @font @keyframes @supports @include @mixin @use @extend @layer @container important from to and not only screen print auto none inherit initial unset";

const languages = [_]Language{
    .{ .names = &.{ "c", "h", "cpp", "c++", "cc", "cxx", "hpp", "objc", "arduino", "glsl" }, .chars = true, .keywords = words(c_words ++ "class concept constexpr const_cast consteval decltype delete dynamic_cast explicit export final friend mutable namespace new noexcept operator override private protected public reinterpret_cast static_assert static_cast template this throw try catch typeid typename using virtual co_await co_return co_yield") },
    .{ .names = &.{ "cs", "csharp", "c#" }, .chars = true, .triple = true, .keywords = words(java_words ++ "as async await base bool checked const decimal delegate event explicit extern fixed foreach get implicit in init internal is lock nameof namespace object operator out override params partial readonly record ref sbyte sealed set sizeof string struct typeof uint ulong unsafe ushort using virtual volatile where yield") },
    .{ .names = &.{"java"}, .chars = true, .triple = true, .keywords = words(java_words ++ "assert native record sealed strictfp synchronized transient volatile yield") },
    .{ .names = &.{ "kotlin", "kt", "kts" }, .chars = true, .triple = true, .keywords = words("abstract as break by catch class companion const continue constructor crossinline data do else enum false final finally for fun if import in infix init inline inner interface internal is lateinit null object open operator out override package private protected public reified return sealed super suspend this throw true try typealias val var vararg when where while") },
    .{ .names = &.{ "js", "javascript", "jsx", "mjs", "node" }, .long = "`", .keywords = words(js_words) },
    .{ .names = &.{ "ts", "typescript", "tsx" }, .long = "`", .keywords = words(js_words ++ "abstract any as asserts bigint boolean declare enum implements infer interface is keyof namespace never number object private protected public readonly satisfies string symbol type unique unknown") },
    .{ .names = &.{ "json", "jsonc", "json5" }, .keywords = words("true false null") },
    .{ .names = &.{ "python", "py", "python3" }, .line = &.{"#"}, .block = null, .triple = true, .keywords = words("and as assert async await break case class continue def del elif else except False finally for from global if import in is lambda match None nonlocal not or pass raise return self True try while with yield") },
    .{ .names = &.{ "go", "golang" }, .chars = true, .long = "`", .verbatim = "`", .keywords = words("any bool break byte case chan complex64 complex128 const continue default defer else error fallthrough false float32 float64 for func go goto if import int int8 int16 int32 int64 interface iota map nil package range return rune select string struct switch true type uint uint8 uint16 uint32 uint64 uintptr var") },
    .{ .names = &.{ "rust", "rs" }, .chars = true, .long = "\"", .keywords = words("as async await bool break char const continue crate dyn else enum extern f32 f64 false fn for i8 i16 i32 i64 i128 if impl in isize let loop match mod move mut pub ref return Self self static str struct super trait true type u8 u16 u32 u64 u128 union unsafe use usize where while") },
    .{ .names = &.{ "zig", "zon" }, .chars = true, .block = null, .raw = "\\\\", .keywords = words("addrspace align allowzero and anyerror anyframe anyopaque anytype asm bool break callconv catch comptime comptime_float comptime_int const continue defer else enum errdefer error export extern f16 f32 f64 f80 f128 false fn for if i8 i16 i32 i64 i128 inline isize linksection noalias noinline noreturn nosuspend null opaque or orelse packed pub resume return struct suspend switch test threadlocal true try type u8 u16 u32 u64 u128 undefined union unreachable usize var void volatile while") },
    .{ .names = &.{ "sh", "bash", "shell", "zsh", "fish", "dockerfile", "docker", "make", "makefile" }, .line = &.{"#"}, .block = null, .long = "\"'", .verbatim = "'", .keywords = words(sh_words) },
    // Mostly what programs print, where an apostrophe opens nothing.
    .{ .names = &.{"console"}, .line = &.{"#"}, .block = null, .keywords = words(sh_words) },
    .{ .names = &.{ "sql", "postgres", "postgresql", "mysql", "sqlite" }, .line = &.{"--"}, .long = "'", .verbatim = "'", .quotes = "\"", .any_case = true, .keywords = words("add all alter and as asc begin between by case check column commit constraint create cross database default delete desc distinct drop else end exists foreign from full group having if in index inner insert into is join key left like limit not null offset on or order outer primary references returning right rollback select set table then transaction trigger union unique update using values view when where with integer int bigint text varchar boolean timestamp real blob true false") },
    .{ .names = &.{ "yaml", "yml", "toml", "ini", "conf", "cfg", "properties", "env" }, .line = &.{ "#", ";" }, .block = null, .triple = true, .keywords = words("true false null yes no on off") },
    .{ .names = &.{"css"}, .line = &.{}, .keywords = words(css_words) },
    .{ .names = &.{ "scss", "sass", "less" }, .keywords = words(css_words) },
    .{ .names = &.{"lua"}, .line = &.{"--"}, .block = .{ "--[[", "]]" }, .keywords = words("and break do else elseif end false for function goto if in local nil not or repeat return then true until while") },
    .{ .names = &.{ "ruby", "rb" }, .line = &.{"#"}, .block = null, .long = "\"'", .keywords = words("alias and begin break case class def defined do else elsif end ensure false for if in module next nil not or redo require rescue retry return self super then true undef unless until when while yield") },
    .{ .names = &.{"php"}, .line = &.{ "//", "#" }, .long = "\"'", .keywords = words("abstract and array as break case catch class clone const continue declare default do echo else elseif empty enum extends false final finally fn for foreach function global if implements include include_once instanceof interface isset match namespace new null or print private protected public readonly require require_once return static switch throw trait true try unset use var while yield") },
    .{ .names = &.{"swift"}, .quotes = "\"", .triple = true, .keywords = words("actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough false fileprivate final for func guard if import in init inout internal is lazy let mutating nil open operator override private protocol public repeat rethrows return self Self some static struct subscript super switch throw throws true try typealias unowned var weak where while") },
};

/// The colours of `code`, in order and apart from each other. None if the language is unknown.
pub fn tokens(a: std.mem.Allocator, language: Text, code: Text) error{OutOfMemory}![]const Token {
    var lexer: Lexer = .{ .a = a, .code = code };
    var buffer: [16]u8 = undefined;
    if (language.len > buffer.len) return &.{};
    const name = std.ascii.lowerString(&buffer, language);
    for ([_]Text{ "html", "xml", "svg", "vue", "svelte" }) |known| if (std.mem.eql(u8, name, known)) {
        try lexer.markup();
        return lexer.out.items;
    };
    for ([_]Text{ "diff", "patch" }) |known| if (std.mem.eql(u8, name, known)) {
        try lexer.diff();
        return lexer.out.items;
    };
    for (&languages) |*known| for (known.names) |own| if (std.mem.eql(u8, name, own)) {
        try lexer.source(known);
        return lexer.out.items;
    };
    return &.{};
}

const Lexer = struct {
    a: std.mem.Allocator,
    code: Text,
    at: usize = 0,
    out: std.ArrayList(Token) = .empty,
    /// Up to here, no quote of that kind ends one that was opened. So a long text is not searched
    /// again and again.
    unclosed: [256]usize = @splat(0),

    fn take(l: *Lexer, end: usize, kind: Kind) !void {
        if (end > l.at) try l.out.append(l.a, .{ .start = l.at, .end = end, .kind = kind });
        l.at = end;
    }

    fn starts(l: *Lexer, text: Text) bool {
        return std.mem.startsWith(u8, l.code[l.at..], text);
    }

    fn lineEnd(l: *Lexer) usize {
        return std.mem.findScalarPos(u8, l.code, l.at, '\n') orelse l.code.len;
    }

    /// The end of what goes on from here up to `text`, or of the code.
    fn past(l: *Lexer, skip: usize, text: Text) usize {
        const found = std.mem.findPos(u8, l.code, @min(l.at + skip, l.code.len), text) orelse return l.code.len;
        return found + text.len;
    }

    fn afterSpace(l: *Lexer) bool {
        return l.at == 0 or std.ascii.isWhitespace(l.code[l.at - 1]);
    }

    /// After a dot, but not after a range such as `0..`.
    fn isMember(l: *Lexer) bool {
        return l.at > 0 and l.code[l.at - 1] == '.' and (l.at == 1 or l.code[l.at - 2] != '.');
    }

    fn source(l: *Lexer, language: *const Language) !void {
        while (l.at < l.code.len and l.out.items.len < max_tokens) {
            const ch = l.code[l.at];
            if (language.block) |block| if (l.starts(block[0])) {
                try l.take(l.past(block[0].len, block[1]), .comment);
                continue;
            };
            if (for (language.line) |mark| {
                // `$#` and `a#b` are no comments, and `http://` is none in a text without quotes.
                if (l.starts(mark) and (if (mark.len > 1) l.at == 0 or l.code[l.at - 1] != ':' else l.afterSpace())) break true;
            } else false) {
                try l.take(l.lineEnd(), .comment);
                continue;
            }
            if (language.raw) |raw| if (l.starts(raw)) {
                try l.take(l.lineEnd(), .string);
                continue;
            };
            // An escaped quote opens nothing. Other characters can have several bytes.
            if (ch == '\\' and l.at + 1 < l.code.len and std.ascii.isAscii(l.code[l.at + 1])) {
                l.at += 2;
                continue;
            }
            if (l.stringEnd(language, ch)) |end| {
                try l.take(end, .string);
                continue;
            }
            if (std.ascii.isDigit(ch)) {
                var end = l.at + 1;
                while (end < l.code.len and (isWord(l.code[end]) or (l.code[end] == '.' and end + 1 < l.code.len and std.ascii.isDigit(l.code[end + 1])))) end += 1;
                try l.take(end, .number);
                continue;
            }
            if (isWord(ch) or ((ch == '@' or ch == '#') and l.at + 1 < l.code.len and isWord(l.code[l.at + 1]))) {
                var end = l.at + 1;
                while (end < l.code.len and isWord(l.code[end])) end += 1;
                if (!l.isMember() and isKeyword(language, l.code[l.at..end])) {
                    try l.take(end, .keyword);
                } else if (end < l.code.len and l.code[end] == '(') {
                    try l.take(end, .function);
                } else l.at = end;
                continue;
            }
            l.at += 1;
        }
    }

    fn stringEnd(l: *Lexer, language: *const Language, quote: u8) ?usize {
        const long = std.mem.findScalar(u8, language.long, quote) != null;
        if (!long and std.mem.findScalar(u8, language.quotes, quote) == null) return null;
        const three = [_]u8{ quote, quote, quote };
        if (language.triple and quote != '`' and l.starts(&three)) return l.past(3, &three);
        if (language.chars and quote == '\'') return l.charEnd();
        const escapes = std.mem.findScalar(u8, language.verbatim, quote) == null;
        if (l.at < l.unclosed[quote]) return null;
        var end = l.at + 1;
        while (end < l.code.len and (long or l.code[end] != '\n')) : (end += 1) {
            if (escapes and l.code[end] == '\\') end += 1 else if (l.code[end] == quote) return end + 1;
        }
        l.unclosed[quote] = @min(end, l.code.len);
        return null;
    }

    fn charEnd(l: *Lexer) ?usize {
        const rest = l.code[l.at + 1 ..];
        if (rest.len == 0) return null;
        if (rest[0] == '\\') {
            const short = rest[0..@min(rest.len, 12)];
            return l.at + 2 + (std.mem.findScalarPos(u8, short, 2, '\'') orelse return null);
        }
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return null;
        return if (rest.len > len and rest[len] == '\'') l.at + 2 + len else null;
    }

    fn markup(l: *Lexer) !void {
        var in_tag = false;
        while (l.at < l.code.len and l.out.items.len < max_tokens) {
            const ch = l.code[l.at];
            if (l.starts("<!--")) {
                try l.take(l.past(4, "-->"), .comment);
            } else if (ch == '<') {
                var end = l.at + 1;
                while (end < l.code.len and (isWord(l.code[end]) or std.mem.findScalar(u8, "/!?:-.", l.code[end]) != null)) end += 1;
                in_tag = end > l.at + 1;
                if (in_tag) try l.take(end, .keyword) else l.at = end;
            } else if (in_tag and (ch == '"' or ch == '\'')) {
                try l.take(l.past(1, &.{ch}), .string);
            } else if (in_tag and (ch == '>' or l.starts("/>") or l.starts("?>"))) {
                in_tag = false;
                try l.take(l.at + @as(usize, if (ch == '>') 1 else 2), .keyword);
            } else l.at += 1;
        }
    }

    fn diff(l: *Lexer) !void {
        while (l.at < l.code.len and l.out.items.len < max_tokens) {
            const end = l.lineEnd();
            switch (l.code[l.at]) {
                '+' => try l.take(end, .string),
                '-' => try l.take(end, .removed),
                '@' => try l.take(end, .comment),
                else => {},
            }
            l.at = end + 1;
        }
    }
};

fn isWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 0x80;
}

fn isKeyword(language: *const Language, word: Text) bool {
    var buffer: [24]u8 = undefined;
    if (word.len > buffer.len) return false;
    return language.keywords.has(if (language.any_case) std.ascii.lowerString(&buffer, word) else word);
}

fn expectTokens(language: Text, code: Text, expected: Text) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var at: usize = 0;
    for (try tokens(arena.allocator(), language, code)) |token| {
        try std.testing.expect(token.start >= at and token.end > token.start and token.end <= code.len);
        at = token.end;
        try out.writer.print("{s}({s})", .{ @tagName(token.kind)[0..1], code[token.start..token.end] });
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

test "code gets its colours by language" {
    try expectTokens("zig", "const a = @min(b, 0x1f); // \"c\"", "k(const)f(@min)n(0x1f)c(// \"c\")");
    try expectTokens("zig", "x = '\\u{1F600}' ++ '\\'' ++ \"a\\\"b\";\n  \\\\raw \"\n1..20", "s('\\u{1F600}')s('\\'')s(\"a\\\"b\")s(\\\\raw \")n(1)n(20)");
    try expectTokens("rs", "fn f<'a, 'b>(x: &'a str) { 'è' }", "k(fn)k(str)s('è')");
    try expectTokens("Python", "def f(x):\n  \"\"\"a\n  'b\"\"\" # it's\n  return x#1", "k(def)f(f)s(\"\"\"a\n  'b\"\"\")c(# it's)k(return)");
    try expectTokens("js", "const a = `b\n${c}` + 1.5; /* d", "k(const)s(`b\n${c}`)n(1.5)c(/* d)");
    try expectTokens("sh", "if [ $# -gt 1 ]; then echo 'a\nb'; fi # c", "k(if)n(1)k(then)k(echo)s('a\nb')k(fi)c(# c)");
    try expectTokens("sql", "SELECT a from b -- c", "k(SELECT)k(from)c(-- c)");
    try expectTokens("cpp", "#include <a>\nint b;", "k(#include)k(int)");
    try expectTokens("json", "{\"a\": [1, true]}", "s(\"a\")n(1)k(true)");
    try expectTokens("html", "<a href=\"b\">it's</a><!-- c --><br/>", "k(<a)s(\"b\")k(>)k(</a)k(>)c(<!-- c -->)k(<br/)k(>)");
    try expectTokens("diff", "@@ 1\n+a\n-b\n c", "c(@@ 1)s(+a)r(-b)");
    // A backslash escapes a quote in the code, but not inside some strings.
    try expectTokens("sh", "echo it\\'s; if x\necho 'a\\' 'b'", "k(echo)k(if)k(echo)s('a\\')s('b')");
    try expectTokens("sql", "like '%\\' and 'x' -- 'q'", "k(like)s('%\\')k(and)s('x')c(-- 'q')");
    try expectTokens("go", "`C:\\` + `b`", "s(`C:\\`)s(`b`)");
    try expectTokens("console", "$ echo a\ncan't open\nif it's 1", "k(echo)k(if)n(1)");
    try expectTokens("css", "a { b: url(https://x.com); color: inherit } @font-face", "f(url)k(inherit)k(@font)");
    try expectTokens("scss", "a: url(http://x.com) // c", "f(url)c(// c)");
    // The name of a member is no keyword.
    try expectTokens("js", "app.get(x); m.type; [...new y]", "f(get)k(new)");
    // Neither a quote without an end nor a language nobody knows does harm.
    try expectTokens("yaml", "a: don't\nb: 'c'", "s('c')");
    for ([_]Text{ "", "text", "a language with a long name" }) |unknown| try expectTokens(unknown, "if 1", "");
}

test "code of any content is read once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (&languages) |*language| {
        try expectTokens(language.names[0], "", "");
        for ([_]Text{ "'", "\"", "\\'", "\\\"", "`", "/*", "'''", "\"\"\"", "<", "<a '", "\xff", "#", "@", "1." }) |part| {
            const code = try a.alloc(u8, 16 * 1024 / part.len * part.len);
            for (code, 0..) |*to, index| to.* = part[index % part.len];
            for ([_]Text{ language.names[0], "html", "diff" }) |name| {
                const found = try tokens(a, name, code);
                try std.testing.expect(found.len <= max_tokens);
                if (found.len > 0) try std.testing.expect(found[found.len - 1].end <= code.len);
            }
        }
    }
}
