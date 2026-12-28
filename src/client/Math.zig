//! LaTeX math as Unicode text, for formulas in messages. It covers what people write in a chat. A
//! command that it does not know stays as written.
const std = @import("std");
const Text = []const u8;

/// Longer sources show as written.
const max_source = 4 * 1024;
/// Deeper groups show as written.
const max_depth = 32;

/// The formula in one line, or with `display` in the lines that it is written in. Pass an arena.
// ponytail: fractions and matrices are written in a line, `(a + b)/c`. Boxes for them need a layout of their own in the view.
pub fn render(a: std.mem.Allocator, tex: Text, display: bool) error{OutOfMemory}!Text {
    const source = std.mem.trim(u8, tex, " \t\r\n");
    if (source.len > max_source or !std.unicode.utf8ValidateSlice(source)) return source;
    var setter: Typesetter = .{ .a = a, .s = source, .row_break = if (display) "\n" else "; " };
    var line: Line = .{ .a = a };
    while (setter.i < source.len) {
        try setter.list(&line);
        // What ends a group that was never opened.
        if (setter.i < source.len) switch (source[setter.i]) {
            '\\' => try setter.stray(&line),
            else => setter.i += 1,
        };
    }
    const shown = std.mem.trim(u8, line.out.items, " \n");
    return if (shown.len == 0) source else shown;
}

const Class = enum { none, ord, op, func, bin, rel, open, close, punct };

const Line = struct {
    a: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    prev: Class = .none,
    space: bool = false,
    /// Without spaces, as in an exponent.
    tight: bool = false,

    fn put(l: *Line, text: Text, wanted: Class) !void {
        if (text.len == 0) return;
        const unary = wanted == .bin and switch (l.prev) {
            .none, .op, .func, .bin, .rel, .open, .punct => true,
            .ord, .close => false,
        };
        const class: Class = if (unary) .ord else wanted;
        const apart = switch (class) {
            .bin, .rel => true,
            .ord, .op, .func => l.prev == .op or l.prev == .func or ((class == .op or class == .func) and (l.prev == .ord or l.prev == .close)),
            .open => l.prev == .op,
            .none, .close, .punct => false,
        };
        if ((l.space and class != .close and class != .punct) or (apart and !l.tight)) try l.blank();
        try l.out.appendSlice(l.a, text);
        l.space = !l.tight and (class == .bin or class == .rel or class == .punct);
        // A sign belongs to what follows it.
        l.prev = if (unary) .open else class;
    }

    fn blank(l: *Line) !void {
        const text = l.out.items;
        if (text.len > 0 and text[text.len - 1] != ' ' and text[text.len - 1] != '\n') try l.out.append(l.a, ' ');
    }

    fn row(l: *Line, text: Text) !void {
        l.out.items.len = std.mem.trimEnd(u8, l.out.items, " ").len;
        if (l.out.items.len > 0) try l.out.appendSlice(l.a, text);
        l.prev = .none;
        l.space = false;
    }
};

const Typesetter = struct {
    a: std.mem.Allocator,
    s: Text,
    i: usize = 0,
    depth: usize = 0,
    row_break: Text,

    /// Up to the end of the group, the cell, the row or the environment, which stays to be read.
    fn list(t: *Typesetter, line: *Line) error{OutOfMemory}!void {
        while (t.i < t.s.len) {
            switch (t.s[t.i]) {
                '}', '&' => return,
                '\\' => if (t.ends("\\\\") or t.ends("\\end")) return,
                else => {},
            }
            try t.atom(line);
        }
    }

    fn ends(t: *Typesetter, what: Text) bool {
        const rest = t.s[t.i..];
        return std.mem.startsWith(u8, rest, what) and (what.len == 2 or rest.len == what.len or !std.ascii.isAlphabetic(rest[what.len]));
    }

    /// A row or the end of an environment, outside of one.
    fn stray(t: *Typesetter, line: *Line) !void {
        if (t.ends("\\\\")) {
            t.i += 2;
            return line.row(t.row_break);
        }
        t.i += "\\end".len;
        _ = t.raw();
    }

    fn atom(t: *Typesetter, line: *Line) error{OutOfMemory}!void {
        const ch = t.s[t.i];
        switch (ch) {
            '\\' => return t.command(line),
            '{' => return line.put(try t.argument(line.tight), .ord),
            '^', '_' => {
                t.i += 1;
                const script = try t.argument(true);
                return line.out.appendSlice(t.a, try scripted(t.a, script, ch));
            },
            ' ', '\t', '\r', '\n' => t.i += 1,
            '~' => {
                t.i += 1;
                line.space = true;
            },
            '\'' => {
                t.i += 1;
                try line.out.appendSlice(t.a, "′");
            },
            else => {
                const len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
                const text = t.s[t.i..][0..len];
                t.i += len;
                try line.put(switch (ch) {
                    '-' => "−",
                    '*' => "∗",
                    else => text,
                }, switch (ch) {
                    '+', '-', '*' => .bin,
                    '=', '<', '>', ':' => .rel,
                    '(', '[' => .open,
                    ')', ']', '!' => .close,
                    ',', ';' => .punct,
                    else => .ord,
                });
            },
        }
    }

    /// The next group, command or character on its own.
    fn argument(t: *Typesetter, tight: bool) error{OutOfMemory}!Text {
        t.blanks();
        if (t.i == t.s.len) return "";
        if (t.depth == max_depth) return t.raw();
        t.depth += 1;
        defer t.depth -= 1;
        var line: Line = .{ .a = t.a, .tight = tight };
        switch (t.s[t.i]) {
            '{' => {
                t.i += 1;
                while (true) {
                    try t.list(&line);
                    if (t.i == t.s.len) break;
                    if (t.s[t.i] == '}') {
                        t.i += 1;
                        break;
                    }
                    if (t.s[t.i] == '&') t.i += 1 else try t.stray(&line);
                }
            },
            '}', '&' => {},
            '\\' => if (!t.ends("\\\\") and !t.ends("\\end")) try t.command(&line),
            else => try t.atom(&line),
        }
        return std.mem.trim(u8, line.out.items, " ");
    }

    fn blanks(t: *Typesetter) void {
        while (t.i < t.s.len and std.ascii.isWhitespace(t.s[t.i])) t.i += 1;
    }

    /// The source of the next group without its braces, or of the next character.
    fn raw(t: *Typesetter) Text {
        t.blanks();
        if (t.i == t.s.len) return "";
        const start = t.i;
        if (t.s[start] != '{') {
            t.i += std.unicode.utf8ByteSequenceLength(t.s[start]) catch 1;
            return t.s[start..t.i];
        }
        var open: usize = 0;
        while (t.i < t.s.len) : (t.i += 1) switch (t.s[t.i]) {
            '\\' => t.i = @min(t.i + 1, t.s.len - 1),
            '{' => open += 1,
            '}' => {
                open -= 1;
                if (open == 0) {
                    t.i += 1;
                    return t.s[start + 1 .. t.i - 1];
                }
            },
            else => {},
        };
        return t.s[start + 1 ..];
    }

    fn command(t: *Typesetter, line: *Line) error{OutOfMemory}!void {
        const start = t.i;
        t.i += 1;
        if (t.i == t.s.len) return line.put("\\", .ord);
        while (t.i < t.s.len and std.ascii.isAlphabetic(t.s[t.i])) t.i += 1;
        if (t.i == start + 1) {
            // `raw` can stop only at whole characters.
            t.i += std.unicode.utf8ByteSequenceLength(t.s[t.i]) catch 1;
            const text = t.s[start + 1 .. t.i];
            return switch (text[0]) {
                ' ', ',', ':', ';', '>', '\n' => line.space = true,
                '!' => {},
                '{' => line.put("{", .open),
                '}' => line.put("}", .close),
                '|' => line.put("‖", .ord),
                else => line.put(text, .ord),
            };
        }
        const name = t.s[start + 1 .. t.i];
        if (symbols.get(name)) |symbol| return line.put(symbol[0], symbol[1]);
        switch (commands.get(name) orelse {
            if (functions.has(name)) return line.put(name, .func);
            try line.put(t.s[start..t.i], .ord);
            // Or its argument would look like a part of the name.
            line.space = true;
            return;
        }) {
            .fraction => {
                const above = try t.argument(line.tight);
                const below = try t.argument(line.tight);
                try line.put(try std.fmt.allocPrint(t.a, "{s}/{s}", .{ try grouped(t.a, above), try grouped(t.a, below) }), .ord);
            },
            .binomial => {
                const above = try t.argument(true);
                const below = try t.argument(true);
                try line.put(try std.fmt.allocPrint(t.a, "C({s}, {s})", .{ above, below }), .ord);
            },
            .root => {
                t.blanks();
                var degree: Text = "";
                if (t.i < t.s.len and t.s[t.i] == '[') if (std.mem.findScalarPos(u8, t.s, t.i, ']')) |end| {
                    degree = std.mem.trim(u8, t.s[t.i + 1 .. end], " ");
                    t.i = end + 1;
                };
                const sign = if (degree.len == 0 or std.mem.eql(u8, degree, "2"))
                    "√"
                else if (std.mem.eql(u8, degree, "3"))
                    "∛"
                else if (std.mem.eql(u8, degree, "4"))
                    "∜"
                else
                    try std.mem.concat(t.a, u8, &.{ try mapped(t.a, degree, '^') orelse degree, "√" });
                const under = try t.argument(line.tight);
                try line.put(try std.mem.concat(t.a, u8, &.{ sign, try grouped(t.a, under) }), .ord);
            },
            .text => {
                const text = t.raw();
                try line.out.appendSlice(t.a, if (line.space) " " else "");
                line.space = false;
                try line.out.appendSlice(t.a, text);
                line.prev = .ord;
            },
            .name => try line.put(t.raw(), .func),
            .style => {},
            .double => try line.put(try doubled(t.a, try t.argument(line.tight)), .ord),
            .plain => try line.put(try t.argument(line.tight), .ord),
            .accent => {
                const under = try t.argument(line.tight);
                const mark = accents.get(name).?;
                // Over more than a letter it would sit on the last one only.
                const single = (std.unicode.utf8CountCodepoints(under) catch 0) == 1;
                try line.put(if (single) try std.mem.concat(t.a, u8, &.{ under, mark }) else try grouped(t.a, under), .ord);
            },
            .not => {
                t.blanks();
                if (t.depth == max_depth) return line.put(t.s[start..t.i], .ord);
                t.depth += 1;
                defer t.depth -= 1;
                var next: Line = .{ .a = t.a, .tight = true };
                if (t.i < t.s.len and std.mem.findScalar(u8, "}&", t.s[t.i]) == null and !t.ends("\\\\") and !t.ends("\\end") and !t.ends("\\not")) try t.atom(&next);
                try line.put(try std.mem.concat(t.a, u8, &.{ next.out.items, "\u{338}" }), .rel);
            },
            .left, .right => |side| {
                t.blanks();
                if (t.i == t.s.len) return;
                if (t.s[t.i] == '.') {
                    t.i += 1;
                    return;
                }
                var next: Line = .{ .a = t.a, .tight = true };
                if (t.s[t.i] == '\\') {
                    if (t.ends("\\\\") or t.ends("\\end") or t.ends("\\left") or t.ends("\\right")) return;
                    if (t.depth == max_depth) return line.put(t.s[start..t.i], .ord);
                    t.depth += 1;
                    defer t.depth -= 1;
                    try t.command(&next);
                } else {
                    const len = std.unicode.utf8ByteSequenceLength(t.s[t.i]) catch 1;
                    try next.out.appendSlice(t.a, t.s[t.i..][0..len]);
                    t.i += len;
                }
                try line.put(next.out.items, if (side == .left) .open else .close);
            },
            .size => {
                t.blanks();
            },
            .begin => try t.environment(line),
        }
    }

    fn environment(t: *Typesetter, line: *Line) error{OutOfMemory}!void {
        const name = std.mem.trimEnd(u8, t.raw(), "*");
        const around: ?[2]Text = for ([_]struct { Text, [2]Text }{
            .{ "matrix", .{ "[", "]" } },
            .{ "smallmatrix", .{ "[", "]" } },
            .{ "bmatrix", .{ "[", "]" } },
            .{ "pmatrix", .{ "(", ")" } },
            .{ "vmatrix", .{ "|", "|" } },
            .{ "Vmatrix", .{ "‖", "‖" } },
            .{ "Bmatrix", .{ "{", "}" } },
            .{ "array", .{ "[", "]" } },
            .{ "cases", .{ "{ ", "" } },
        }) |known| {
            if (std.mem.eql(u8, name, known[0])) break known[1];
        } else null;
        if (std.mem.eql(u8, name, "array")) _ = t.raw();
        if (t.depth == max_depth) return;
        t.depth += 1;
        defer t.depth -= 1;
        // Lines that are aligned with each other stay lines.
        var rows: Line = .{ .a = t.a, .tight = false };
        while (t.i < t.s.len) {
            try t.list(&rows);
            if (t.i == t.s.len) break;
            if (t.s[t.i] == '&') {
                t.i += 1;
                if (around != null) {
                    rows.out.items.len = std.mem.trimEnd(u8, rows.out.items, " ").len;
                    try rows.out.appendSlice(t.a, ", ");
                    rows.prev = .none;
                    rows.space = false;
                }
            } else if (t.s[t.i] == '}') {
                t.i += 1;
            } else if (t.ends("\\end")) {
                t.i += "\\end".len;
                _ = t.raw();
                break;
            } else {
                t.i += 2;
                try rows.row(if (around != null) "; " else t.row_break);
            }
        }
        const inside = std.mem.trimEnd(u8, rows.out.items, " ;\n");
        const edges = around orelse .{ "", "" };
        try line.put(try std.mem.concat(t.a, u8, &.{ edges[0], inside, edges[1] }), .ord);
    }
};

/// In parentheses if it is more than a number, a name or something that already has them.
fn grouped(a: std.mem.Allocator, text: Text) !Text {
    const simple = for (text) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch >= 0x80)) break false;
    } else (std.mem.find(u8, text, "−") orelse 0) == 0;
    // `2a` below a line is one thing, but `1/2a` is read as another.
    const digit = std.mem.findAny(u8, text, "0123456789") != null;
    const letter = for (text) |ch| {
        if (std.ascii.isAlphabetic(ch) or ch == 0xce or ch == 0xcf) break true;
    } else false;
    if (simple and !(digit and letter and std.ascii.isDigit(text[0])) or wrapped(text)) return text;
    return std.fmt.allocPrint(a, "({s})", .{text});
}

fn wrapped(text: Text) bool {
    if (text.len < 2 or text[0] != '(' or text[text.len - 1] != ')') return false;
    var open: usize = 0;
    for (text, 0..) |ch, i| switch (ch) {
        '(' => open += 1,
        ')' => {
            if (open == 0) return false;
            open -= 1;
            if (open == 0 and i + 1 < text.len) return false;
        },
        else => {},
    };
    return open == 0;
}

/// An exponent or index in small characters if there are some for all of it, `^(…)` or `_(…)` if not.
fn scripted(a: std.mem.Allocator, text: Text, kind: u8) !Text {
    if (text.len == 0) return "";
    if (try mapped(a, text, kind)) |small| return small;
    const single = (std.unicode.utf8CountCodepoints(text) catch 0) == 1;
    return std.fmt.allocPrint(a, "{c}{s}{s}{s}", .{ kind, if (single or wrapped(text)) "" else "(", text, if (single or wrapped(text)) "" else ")" });
}

fn mapped(a: std.mem.Allocator, text: Text, kind: u8) !?Text {
    var out: std.ArrayList(u8) = .empty;
    var points = std.unicode.Utf8View.initUnchecked(text).iterator();
    const from, const to = if (kind == '^') .{ above_from, above_to } else .{ below_from, below_to };
    next: while (points.nextCodepointSlice()) |point| {
        var plain = std.unicode.Utf8View.initUnchecked(from).iterator();
        var small = std.unicode.Utf8View.initUnchecked(to).iterator();
        while (plain.nextCodepointSlice()) |known| {
            const other = small.nextCodepointSlice().?;
            if (std.mem.eql(u8, known, point)) {
                try out.appendSlice(a, other);
                continue :next;
            }
        }
        return null;
    }
    return out.items;
}

const above_from = "0123456789+−=()abcdefghijklmnoprstuvwxyzABDEGHIJKLMNOPRTUVWβγδθφχ′°∗†‡ ,";
const above_to = "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻᴬᴮᴰᴱᴳᴴᴵᴶᴷᴸᴹᴺᴼᴾᴿᵀᵁⱽᵂᵝᵞᵟᶿᵠᵡ′°*†‡ ,";
const below_from = "0123456789+−=()aehijklmnoprstuvxβγρφχ ,";
const below_to = "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓᵦᵧᵨᵩᵪ ,";

/// Letters with a double line, as far as every font with math has them.
fn doubled(a: std.mem.Allocator, text: Text) !Text {
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| switch (ch) {
        'C' => try out.appendSlice(a, "ℂ"),
        'H' => try out.appendSlice(a, "ℍ"),
        'N' => try out.appendSlice(a, "ℕ"),
        'P' => try out.appendSlice(a, "ℙ"),
        'Q' => try out.appendSlice(a, "ℚ"),
        'R' => try out.appendSlice(a, "ℝ"),
        'Z' => try out.appendSlice(a, "ℤ"),
        else => try out.append(a, ch),
    };
    return out.items;
}

const Command = enum { fraction, binomial, root, text, name, style, double, plain, accent, not, left, right, size, begin };

const commands: std.StaticStringMap(Command) = .initComptime(.{
    .{ "frac", .fraction },      .{ "dfrac", .fraction },  .{ "tfrac", .fraction },   .{ "cfrac", .fraction },
    .{ "binom", .binomial },     .{ "sqrt", .root },       .{ "text", .text },        .{ "textrm", .text },
    .{ "textbf", .text },        .{ "textit", .text },     .{ "mbox", .text },        .{ "operatorname", .name },
    .{ "displaystyle", .style }, .{ "textstyle", .style }, .{ "limits", .style },     .{ "nolimits", .style },
    .{ "mathbb", .double },      .{ "mathrm", .plain },    .{ "mathbf", .plain },     .{ "mathit", .plain },
    .{ "mathcal", .plain },      .{ "mathfrak", .plain },  .{ "mathsf", .plain },     .{ "boldsymbol", .plain },
    .{ "bm", .plain },           .{ "boxed", .plain },     .{ "underbrace", .plain }, .{ "overbrace", .plain },
    .{ "hat", .accent },         .{ "widehat", .accent },  .{ "bar", .accent },       .{ "overline", .accent },
    .{ "underline", .accent },   .{ "vec", .accent },      .{ "tilde", .accent },     .{ "widetilde", .accent },
    .{ "dot", .accent },         .{ "ddot", .accent },     .{ "not", .not },          .{ "left", .left },
    .{ "right", .right },        .{ "middle", .size },     .{ "big", .size },         .{ "Big", .size },
    .{ "bigg", .size },          .{ "Bigg", .size },       .{ "bigl", .size },        .{ "bigr", .size },
    .{ "Bigl", .size },          .{ "Bigr", .size },       .{ "begin", .begin },
});

const accents: std.StaticStringMap(Text) = .initComptime(.{
    .{ "hat", "\u{302}" },       .{ "widehat", "\u{302}" }, .{ "bar", "\u{304}" },   .{ "overline", "\u{305}" },
    .{ "underline", "\u{332}" }, .{ "vec", "\u{20d7}" },    .{ "tilde", "\u{303}" }, .{ "widetilde", "\u{303}" },
    .{ "dot", "\u{307}" },       .{ "ddot", "\u{308}" },
});

const functions: std.StaticStringMap(void) = .initComptime(.{
    .{"sin"}, .{"cos"}, .{"tan"}, .{"cot"}, .{"sec"}, .{"csc"},    .{"arcsin"}, .{"arccos"}, .{"arctan"}, .{"sinh"}, .{"cosh"}, .{"tanh"},
    .{"log"}, .{"ln"},  .{"lg"},  .{"exp"}, .{"lim"}, .{"limsup"}, .{"liminf"}, .{"max"},    .{"min"},    .{"sup"},  .{"inf"},  .{"arg"},
    .{"det"}, .{"dim"}, .{"gcd"}, .{"ker"}, .{"deg"}, .{"hom"},    .{"Pr"},
});

const symbols: std.StaticStringMap(struct { Text, Class }) = .initComptime(.{
    // Greek
    .{ "alpha", .{ "α", .ord } },
    .{ "beta", .{ "β", .ord } },
    .{ "gamma", .{ "γ", .ord } },
    .{ "delta", .{ "δ", .ord } },
    .{ "epsilon", .{ "ϵ", .ord } },
    .{ "varepsilon", .{ "ε", .ord } },
    .{ "zeta", .{ "ζ", .ord } },
    .{ "eta", .{ "η", .ord } },
    .{ "theta", .{ "θ", .ord } },
    .{ "vartheta", .{ "ϑ", .ord } },
    .{ "iota", .{ "ι", .ord } },
    .{ "kappa", .{ "κ", .ord } },
    .{ "lambda", .{ "λ", .ord } },
    .{ "mu", .{ "μ", .ord } },
    .{ "nu", .{ "ν", .ord } },
    .{ "xi", .{ "ξ", .ord } },
    .{ "omicron", .{ "ο", .ord } },
    .{ "pi", .{ "π", .ord } },
    .{ "varpi", .{ "ϖ", .ord } },
    .{ "rho", .{ "ρ", .ord } },
    .{ "varrho", .{ "ϱ", .ord } },
    .{ "sigma", .{ "σ", .ord } },
    .{ "varsigma", .{ "ς", .ord } },
    .{ "tau", .{ "τ", .ord } },
    .{ "upsilon", .{ "υ", .ord } },
    .{ "phi", .{ "ϕ", .ord } },
    .{ "varphi", .{ "φ", .ord } },
    .{ "chi", .{ "χ", .ord } },
    .{ "psi", .{ "ψ", .ord } },
    .{ "omega", .{ "ω", .ord } },
    .{ "Gamma", .{ "Γ", .ord } },
    .{ "Delta", .{ "Δ", .ord } },
    .{ "Theta", .{ "Θ", .ord } },
    .{ "Lambda", .{ "Λ", .ord } },
    .{ "Xi", .{ "Ξ", .ord } },
    .{ "Pi", .{ "Π", .ord } },
    .{ "Sigma", .{ "Σ", .ord } },
    .{ "Upsilon", .{ "Υ", .ord } },
    .{ "Phi", .{ "Φ", .ord } },
    .{ "Psi", .{ "Ψ", .ord } },
    .{ "Omega", .{ "Ω", .ord } },
    // Large operators
    .{ "sum", .{ "∑", .op } },
    .{ "prod", .{ "∏", .op } },
    .{ "coprod", .{ "∐", .op } },
    .{ "int", .{ "∫", .op } },
    .{ "iint", .{ "∬", .op } },
    .{ "iiint", .{ "∭", .op } },
    .{ "oint", .{ "∮", .op } },
    .{ "bigcup", .{ "⋃", .op } },
    .{ "bigcap", .{ "⋂", .op } },
    .{ "bigoplus", .{ "⨁", .op } },
    .{ "bigotimes", .{ "⨂", .op } },
    .{ "bigvee", .{ "⋁", .op } },
    .{ "bigwedge", .{ "⋀", .op } },
    // Operators
    .{ "pm", .{ "±", .bin } },
    .{ "mp", .{ "∓", .bin } },
    .{ "times", .{ "×", .bin } },
    .{ "div", .{ "÷", .bin } },
    .{ "cdot", .{ "⋅", .bin } },
    .{ "ast", .{ "∗", .bin } },
    .{ "star", .{ "⋆", .bin } },
    .{ "circ", .{ "∘", .bin } },
    .{ "bullet", .{ "∙", .bin } },
    .{ "cup", .{ "∪", .bin } },
    .{ "cap", .{ "∩", .bin } },
    .{ "setminus", .{ "∖", .bin } },
    .{ "wedge", .{ "∧", .bin } },
    .{ "land", .{ "∧", .bin } },
    .{ "vee", .{ "∨", .bin } },
    .{ "lor", .{ "∨", .bin } },
    .{ "oplus", .{ "⊕", .bin } },
    .{ "ominus", .{ "⊖", .bin } },
    .{ "otimes", .{ "⊗", .bin } },
    .{ "odot", .{ "⊙", .bin } },
    .{ "bmod", .{ "mod", .bin } },
    // Relations
    .{ "leq", .{ "≤", .rel } },
    .{ "le", .{ "≤", .rel } },
    .{ "geq", .{ "≥", .rel } },
    .{ "ge", .{ "≥", .rel } },
    .{ "neq", .{ "≠", .rel } },
    .{ "ne", .{ "≠", .rel } },
    .{ "ll", .{ "≪", .rel } },
    .{ "gg", .{ "≫", .rel } },
    .{ "approx", .{ "≈", .rel } },
    .{ "equiv", .{ "≡", .rel } },
    .{ "sim", .{ "∼", .rel } },
    .{ "simeq", .{ "≃", .rel } },
    .{ "cong", .{ "≅", .rel } },
    .{ "propto", .{ "∝", .rel } },
    .{ "in", .{ "∈", .rel } },
    .{ "notin", .{ "∉", .rel } },
    .{ "ni", .{ "∋", .rel } },
    .{ "subset", .{ "⊂", .rel } },
    .{ "subseteq", .{ "⊆", .rel } },
    .{ "supset", .{ "⊃", .rel } },
    .{ "supseteq", .{ "⊇", .rel } },
    .{ "mid", .{ "∣", .rel } },
    .{ "nmid", .{ "∤", .rel } },
    .{ "parallel", .{ "∥", .rel } },
    .{ "perp", .{ "⟂", .rel } },
    .{ "vdash", .{ "⊢", .rel } },
    .{ "models", .{ "⊨", .rel } },
    .{ "prec", .{ "≺", .rel } },
    .{ "succ", .{ "≻", .rel } },
    .{ "coloneqq", .{ "≔", .rel } },
    .{ "asymp", .{ "≍", .rel } },
    // Arrows
    .{ "to", .{ "→", .rel } },
    .{ "rightarrow", .{ "→", .rel } },
    .{ "leftarrow", .{ "←", .rel } },
    .{ "gets", .{ "←", .rel } },
    .{ "leftrightarrow", .{ "↔", .rel } },
    .{ "Rightarrow", .{ "⇒", .rel } },
    .{ "implies", .{ "⟹", .rel } },
    .{ "impliedby", .{ "⟸", .rel } },
    .{ "Leftarrow", .{ "⇐", .rel } },
    .{ "Leftrightarrow", .{ "⇔", .rel } },
    .{ "iff", .{ "⟺", .rel } },
    .{ "mapsto", .{ "↦", .rel } },
    .{ "longrightarrow", .{ "⟶", .rel } },
    .{ "longleftarrow", .{ "⟵", .rel } },
    .{ "uparrow", .{ "↑", .rel } },
    .{ "downarrow", .{ "↓", .rel } },
    .{ "hookrightarrow", .{ "↪", .rel } },
    .{ "rightharpoonup", .{ "⇀", .rel } },
    .{ "rightleftharpoons", .{ "⇌", .rel } },
    // Signs
    .{ "infty", .{ "∞", .ord } },
    .{ "partial", .{ "∂", .ord } },
    .{ "nabla", .{ "∇", .ord } },
    .{ "forall", .{ "∀", .ord } },
    .{ "exists", .{ "∃", .ord } },
    .{ "nexists", .{ "∄", .ord } },
    .{ "neg", .{ "¬", .ord } },
    .{ "lnot", .{ "¬", .ord } },
    .{ "emptyset", .{ "∅", .ord } },
    .{ "varnothing", .{ "∅", .ord } },
    .{ "hbar", .{ "ℏ", .ord } },
    .{ "ell", .{ "ℓ", .ord } },
    .{ "Re", .{ "ℜ", .ord } },
    .{ "Im", .{ "ℑ", .ord } },
    .{ "aleph", .{ "ℵ", .ord } },
    .{ "wp", .{ "℘", .ord } },
    .{ "angle", .{ "∠", .ord } },
    .{ "triangle", .{ "△", .ord } },
    .{ "prime", .{ "′", .ord } },
    .{ "degree", .{ "°", .ord } },
    .{ "dagger", .{ "†", .ord } },
    .{ "top", .{ "⊤", .ord } },
    .{ "bot", .{ "⊥", .ord } },
    .{ "imath", .{ "ı", .ord } },
    .{ "jmath", .{ "ȷ", .ord } },
    .{ "square", .{ "□", .ord } },
    .{ "checkmark", .{ "✓", .ord } },
    .{ "therefore", .{ "∴", .rel } },
    .{ "because", .{ "∵", .rel } },
    .{ "ldots", .{ "…", .ord } },
    .{ "dots", .{ "…", .ord } },
    .{ "cdots", .{ "⋯", .ord } },
    .{ "vdots", .{ "⋮", .ord } },
    .{ "ddots", .{ "⋱", .ord } },
    .{ "quad", .{ "\u{2003}", .none } },
    .{ "qquad", .{ "\u{2003}\u{2003}", .none } },
    .{ "colon", .{ ":", .punct } },
    .{ "backslash", .{ "\\", .ord } },
    // Brackets
    .{ "langle", .{ "⟨", .open } },
    .{ "rangle", .{ "⟩", .close } },
    .{ "lfloor", .{ "⌊", .open } },
    .{ "rfloor", .{ "⌋", .close } },
    .{ "lceil", .{ "⌈", .open } },
    .{ "rceil", .{ "⌉", .close } },
    .{ "lbrace", .{ "{", .open } },
    .{ "rbrace", .{ "}", .close } },
    .{ "vert", .{ "|", .ord } },
    .{ "Vert", .{ "‖", .ord } },
    .{ "lvert", .{ "|", .open } },
    .{ "rvert", .{ "|", .close } },
});

fn expectMath(tex: Text, expected: Text) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(expected, try render(arena.allocator(), tex, false));
}

test "common formulas become readable text" {
    try expectMath("E=mc^2", "E = mc²");
    try expectMath("\\alpha + \\beta \\leq \\Gamma", "α + β ≤ Γ");
    try expectMath("x = \\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}", "x = (−b ± √(b² − 4ac))/(2a)");
    try expectMath("\\sum_{i=1}^{n} i = \\frac{n(n+1)}{2}", "∑ᵢ₌₁ⁿ i = (n(n + 1))/2");
    try expectMath("\\int_0^\\infty e^{-x^2}\\,dx", "∫₀^∞ e^(−x²) dx");
    try expectMath("\\sin x\\cos(y)", "sin x cos(y)");
    try expectMath("\\lim_{x\\to0} f'(x)", "lim_(x→0) f′(x)");
    try expectMath("f\\colon \\mathbb{R}\\to\\mathbb{R}, x\\mapsto x^{-1}", "f: ℝ → ℝ, x ↦ x⁻¹");
    try expectMath("\\sqrt[3]{x}+\\sqrt[n]2", "∛x + ⁿ√2");
    try expectMath("\\vec{v}\\cdot\\hat n \\not= 0", "v\u{20d7} ⋅ n\u{302} =\u{338} 0");
    try expectMath("a \\in \\left\\{1, 2\\right\\} \\text{ if } b_k", "a ∈ {1, 2} if bₖ");
    try expectMath("\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}", "(a, b; c, d)");
    try expectMath("x^{a+b}_{max} y_q", "xᵃ⁺ᵇₘₐₓy_q");
}

test "what is damaged or unknown stays readable" {
    try expectMath("\\foo{a}", "\\foo a");
    try expectMath("\\frac{a", "a/");
    try expectMath("}x{", "x");
    try expectMath("\\end{x} a \\\\ b", "a; b");
    try expectMath("\\", "\\");
    try expectMath("{}", "{}");
    try expectMath("é \\é", "éé");
    for ([_]Text{ "", "^", "_", "\\left", "\\not", "\\sqrt[", "\\begin", "\\begin{cases}", "\\frac", "\\text{", "\\hat", "&", "\\\\", "\\text{\\", "\\not\\not" }) |tex| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = try render(arena.allocator(), tex, true);
    }
}

test "lines of a formula in its own block stay lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const tex = "\\begin{aligned} a &= b \\\\ &= c \\end{aligned}";
    try std.testing.expectEqualStrings("a = b\n= c", try render(arena.allocator(), tex, true));
    try std.testing.expectEqualStrings("a = b; = c", try render(arena.allocator(), tex, false));
}

test "commands that nest without braces have the same limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{ "\\not\\left", "\\left\\not", "\\not\\hat" }) |pair| {
        for ([_]usize{ 10, 60 }) |count| {
            var tex: std.ArrayList(u8) = .empty;
            for (0..count) |_| try tex.appendSlice(a, pair);
            try tex.appendSlice(a, " x");
            // What is deeper shows as written.
            const shown = try render(a, tex.items, true);
            try std.testing.expectEqual(count == 60, std.mem.find(u8, shown, "\\") != null);
        }
    }
}

test "a hostile formula takes little time and memory" {
    for ([_]Text{ "{", "\\frac{", "x^{", "\\sqrt[", "\\begin{matrix}", "}", "\\left", "^", "\\not", "\\hat", "\\text{", "&\\\\", "\\frac", "x_{\\sqrt{", "\\not\\left", "\\left\\not", "\\not\\hat\\left", "\\not{\\left" }) |part| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var tex: [max_source]u8 = undefined;
        for (&tex, 0..) |*ch, i| ch.* = part[i % part.len];
        const start = std.Io.Clock.awake.now(std.testing.io);
        const shown = try render(arena.allocator(), &tex, true);
        try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 500);
        try std.testing.expect(shown.len <= 4 * max_source);
    }
}
