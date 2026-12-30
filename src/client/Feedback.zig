//! Bug reports and feedback for the people who make Zatrix, as an email that the user sends.
//!
//! Zatrix sends nothing itself: it hands a `mailto:` link to the mail program, where the user sees the
//! whole text first. A report has what the user wrote and, if they allow it, facts about the program.
//! Nothing here knows an account, a room or a token, so none of those can end up in one.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Text = []const u8;

pub const address = "report@zatrix.org";
pub const max_subject = 200;
pub const max_text = 10_000;
/// Windows cuts longer links off, some mail programs too.
const max_url = 2000;

pub const Kind = enum { bug, feedback };

pub const Diagnostics = struct {
    version: Text = build_options.version,
    os: Text = @tagName(builtin.os.tag),
    arch: Text = @tagName(builtin.cpu.arch),
    mode: Text = @tagName(builtin.mode),
    encryption: bool = build_options.crypto_enabled,
    calls: bool = build_options.calls_native,
    math: bool = build_options.math_enabled,
};

pub const Report = struct {
    kind: Kind,
    subject: Text,
    description: Text,
    /// Of a bug only. May be empty.
    steps: Text = "",
    expected: Text = "",
    diagnostics: ?Diagnostics = null,

    pub fn isTooLong(self: Report) bool {
        return trimmed(self.subject).len > max_subject or
            trimmed(self.description).len > max_text or trimmed(self.steps).len > max_text or trimmed(self.expected).len > max_text;
    }

    /// Whether there is something to send, and not too much.
    pub fn isValid(self: Report) bool {
        return trimmed(self.subject).len > 0 and trimmed(self.description).len > 0 and !self.isTooLong();
    }
};

fn trimmed(text: Text) Text {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn yesNo(is_yes: bool) Text {
    return if (is_yes) "yes" else "no";
}

fn subjectLine(a: std.mem.Allocator, report: Report) error{OutOfMemory}![]u8 {
    const line = try std.fmt.allocPrint(a, "[{s}] {s}", .{ if (report.kind == .bug) "Bug" else "Feedback", trimmed(report.subject) });
    // A line break would start another header in the email.
    for (line) |*byte| if (std.ascii.isControl(byte.*)) {
        byte.* = ' ';
    };
    return line;
}

/// The text of the email. Its headings are English for whoever reads it, in every language of the app.
fn body(a: std.mem.Allocator, report: Report) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Hello Zatrix team,\n\n");
    const is_bug = report.kind == .bug;
    try section(a, &out, if (is_bug) "WHAT HAPPENED" else "MY FEEDBACK", report.description);
    if (is_bug) {
        try section(a, &out, "STEPS TO REPRODUCE", report.steps);
        try section(a, &out, "WHAT I EXPECTED", report.expected);
    }
    if (report.diagnostics) |d| try section(a, &out, "ABOUT THIS PROGRAM", try std.fmt.allocPrint(
        a,
        "Zatrix: {s} ({s})\nSystem: {s}, {s}\nEncryption: {s}\nCalls: {s}\nFormulas: {s}",
        .{ d.version, d.mode, d.os, d.arch, yesNo(d.encryption), yesNo(d.calls), yesNo(d.math) },
    ));
    try out.appendSlice(a, "--\nWritten with the report form of Zatrix. Screenshots help, but hide private messages and keys.\n");
    return out.items;
}

fn section(a: std.mem.Allocator, out: *std.ArrayList(u8), title: Text, text: Text) error{OutOfMemory}!void {
    if (trimmed(text).len == 0) return;
    try out.print(a, "{s}\n{s}\n\n", .{ title, trimmed(text) });
}

/// The whole email as text, for whoever sends it in another way.
pub fn plain(a: std.mem.Allocator, report: Report) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "To: {s}\nSubject: {s}\n\n{s}", .{ address, try subjectLine(a, report), try body(a, report) });
}

pub const Email = struct {
    url: Text,
    /// Set if the text does not fit in a link. The email then asks to paste it.
    paste: ?Text = null,
};

/// Allocates in `a` and frees none of it.
pub fn email(a: std.mem.Allocator, report: Report) error{OutOfMemory}!Email {
    const text = try body(a, report);
    const url = try mailto(a, try subjectLine(a, report), text);
    if (url.len <= max_url) return .{ .url = url };
    // Without the subject too, as that can be too long on its own.
    const short: Text = if (report.kind == .bug) "[Bug]" else "[Feedback]";
    return .{ .url = try mailto(a, short, "Please paste the report here. Zatrix has copied it."), .paste = try plain(a, report) };
}

/// A link of RFC 6068, in which a line break is `%0D%0A`.
fn mailto(a: std.mem.Allocator, subject: Text, text: Text) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "mailto:" ++ address ++ "?subject=");
    try escape(a, &out, subject);
    try out.appendSlice(a, "&body=");
    try escape(a, &out, text);
    return out.items;
}

fn escape(a: std.mem.Allocator, out: *std.ArrayList(u8), text: Text) error{OutOfMemory}!void {
    for (text) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => try out.append(a, byte),
        '\r' => {},
        '\n' => try out.appendSlice(a, "%0D%0A"),
        else => try out.print(a, "%{X:0>2}", .{byte}),
    };
}

const example: Report = .{ .kind = .bug, .subject = " The list\njumps ", .description = "First line\nSecond line\n", .steps = "Scroll" };

test "an email has what the user wrote, and facts about the program only if they allow it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const end = "--\nWritten with the report form of Zatrix. Screenshots help, but hide private messages and keys.\n";
    try std.testing.expectEqualStrings("To: report@zatrix.org\nSubject: [Bug] The list jumps\n\nHello Zatrix team,\n\n" ++
        "WHAT HAPPENED\nFirst line\nSecond line\n\nSTEPS TO REPRODUCE\nScroll\n\n" ++ end, try plain(a, example));
    var full = example;
    full.kind = .feedback;
    full.diagnostics = .{ .version = "1.2.3", .os = "linux", .arch = "x86_64", .mode = "Debug", .encryption = true, .calls = false, .math = false };
    // All of it, so that nothing else is added without a look at this list. Steps are of a bug only.
    try std.testing.expectEqualStrings("To: report@zatrix.org\nSubject: [Feedback] The list jumps\n\nHello Zatrix team,\n\n" ++
        "MY FEEDBACK\nFirst line\nSecond line\n\n" ++
        "ABOUT THIS PROGRAM\nZatrix: 1.2.3 (Debug)\nSystem: linux, x86_64\nEncryption: yes\nCalls: no\nFormulas: no\n\n" ++ end, try plain(a, full));
    try std.testing.expect((Diagnostics{}).version.len > 0);
}

test "what the user wrote cannot add anything to the link" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "mailto:report@zatrix.org?subject=a%26bcc%3Dx%40y.z%20%25%23%3F&body=%C3%A8%0D%0A%22%2B",
        try mailto(a, "a&bcc=x@y.z %#?", "è\r\n\"+"),
    );
    const made = try email(a, example);
    try std.testing.expectEqual(null, made.paste);
    try std.testing.expect(std.mem.startsWith(u8, made.url, "mailto:report@zatrix.org?subject=%5BBug%5D%20The%20list%20jumps&body=Hello%20"));
}

test "a text that does not fit in a link is there to paste" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var long = example;
    long.description = &@as([max_text]u8, @splat('a'));
    const made = try email(arena.allocator(), long);
    try std.testing.expect(made.url.len <= max_url);
    try std.testing.expect(std.mem.find(u8, made.url, "paste") != null);
    try std.testing.expect(std.mem.find(u8, made.paste.?, long.description) != null);
}

test "a report needs a subject and a description of a sane size" {
    try std.testing.expect(example.isValid());
    const long: [max_text + 1]u8 = @splat('a');
    for ([_]Report{
        .{ .kind = .bug, .subject = " ", .description = "x" },
        .{ .kind = .bug, .subject = "x", .description = "\n" },
        .{ .kind = .bug, .subject = long[0 .. max_subject + 1], .description = "x" },
        .{ .kind = .bug, .subject = "x", .description = &long },
        .{ .kind = .bug, .subject = "x", .description = "x", .steps = &long },
    }) |bad| try std.testing.expect(!bad.isValid());
}
