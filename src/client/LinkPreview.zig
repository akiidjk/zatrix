//! What the homeserver says about a linked page, as in `GET /_matrix/client/v1/media/preview_url`.
//!
//! Zatrix never connects to the page. Its picture comes from the homeserver too, by `mxc://` address.
//! A message names the address that the homeserver then fetches, so `address` lets only names of
//! public hosts through. What such a name resolves to is for the server to check.
const std = @import("std");
const matrix = @import("matrix");
const session_mod = @import("../session.zig");
const Action = @import("Action.zig");
const Markdown = @import("Markdown.zig");
const Text = []const u8;

pub const max_per_message = 3;
const max_url = 2048;
const max_response = 256 * 1024;
const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } };

/// Text that the page wrote, bounded and on one line.
pub const Preview = struct {
    site: ?Text = null,
    title: ?Text = null,
    description: ?Text = null,
    image: ?matrix.MxcUri = null,
};

/// The part of `url` that a server may be asked about, or null for none. A fragment is only for the
/// browser and can hold a key.
pub fn address(url: Text) ?Text {
    const end = std.mem.findScalar(u8, url, '#') orelse url.len;
    const asked = url[0..end];
    if (asked.len > max_url) return null;
    for (asked) |ch| if (ch <= ' ' or ch == '\\' or ch == 0x7f) return null;
    const secure = std.mem.startsWith(u8, asked, "https://");
    if (!secure and !std.mem.startsWith(u8, asked, "http://")) return null;
    const rest = asked[if (secure) 8 else 7..];
    const authority = rest[0 .. std.mem.findAny(u8, rest, "/?") orelse rest.len];
    var name = authority;
    if (std.mem.findScalar(u8, authority, ':')) |colon| {
        // Other ports would turn the server into a scanner.
        if (!std.mem.eql(u8, authority[colon + 1 ..], if (secure) "443" else "80")) return null;
        name = authority[0..colon];
    }
    return if (isPublicName(name)) asked else null;
}

/// Refuses every IP address, in any notation, and names of a local network.
fn isPublicName(raw: Text) bool {
    const name = if (std.mem.endsWith(u8, raw, ".")) raw[0 .. raw.len - 1] else raw;
    if (name.len > 253) return false;
    // Other characters can be mapped to a dot or a digit by whoever resolves the name.
    var labels = std.mem.splitScalar(u8, name, '.');
    var last: Text = "";
    var count: usize = 0;
    while (labels.next()) |label| : (count += 1) {
        if (label.len == 0) return false;
        for (label) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
        last = label;
    }
    // Also `0x7f.1`, as no top-level domain starts with a digit.
    if (count < 2 or !std.ascii.isAlphabetic(last[0])) return false;
    for ([_]Text{ "localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private", "arpa" }) |local| {
        if (std.ascii.eqlIgnoreCase(last, local)) return false;
    }
    return !std.ascii.eqlIgnoreCase(name, "matrix.to");
}

/// The links of a message that can have a preview, each once and in full. Those in quotes and code
/// do not count.
pub fn links(a: std.mem.Allocator, body: Text) error{OutOfMemory}![]const Text {
    if (body.len > Markdown.max_shown or std.mem.find(u8, body, "://") == null) return &.{};
    var found: std.ArrayList(Text) = .empty;
    for ((try Markdown.parse(a, body)).blocks) |block| {
        if (block.kind == .quote) continue;
        next: for (block.runs) |run| {
            const url = run.url orelse continue;
            const asked = address(url) orelse continue;
            for (found.items) |other| if (std.mem.eql(u8, address(other).?, asked)) continue :next;
            try found.append(a, url);
            if (found.items.len == max_per_message) return found.items;
        }
    }
    return found.items;
}

/// The host of a link that `links` gave.
pub fn host(url: Text) Text {
    const rest = url[std.mem.find(u8, url, "//").? + 2 ..];
    return rest[0 .. std.mem.findAny(u8, rest, ":/?#") orelse rest.len];
}

/// `a` is the arena of the action. `url` must have come from `address`.
pub fn fetch(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const matrix.auth.Session, url: Text) !Action.Outcome {
    const asked = address(url) orelse return .{ .failed = .{ .kind = .invalid_request } };
    const base = std.mem.trimEnd(u8, session.base_url, "/");
    const target = try std.fmt.allocPrint(a, "{s}/_matrix/client/v1/media/preview_url?url={f}", .{ base, std.fmt.alt(std.Uri.Component{ .raw = asked }, .formatEscaped) });
    const response = http.get(a, target, .{
        .max_body_bytes = max_response,
        .timeout = timeout,
        .headers = &.{.{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", session.access_token }) }},
        .credential_policy = switch (session.scheme_policy) {
            .https_only => .https_only,
            .allow_loopback_http => .allow_loopback_http,
        },
    }) catch |err| return switch (err) {
        error.Canceled, error.OutOfMemory, error.ConcurrencyUnavailable => err,
        else => .{ .failed = .{ .kind = .network, .retryable = true } },
    };
    if (response.status != 200) {
        var failure: Action.Failure = .fromStatus(response.status, response.retry_after, io);
        // Not worth a sign-out. The sync finds out by itself.
        failure.session_ended = false;
        return .{ .failed = failure };
    }
    return .{ .link_preview = try parse(a, response.body) };
}

/// Null when the server knows nothing that is worth a card.
fn parse(a: std.mem.Allocator, body: Text) error{OutOfMemory}!?Preview {
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{ .parse_numbers = false }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (value != .object) return null;
    const image: ?matrix.MxcUri = if (value.object.get("og:image")) |field| (if (field == .string) matrix.MxcUri.parse(field.string) catch null else null) else null;
    const preview: Preview = .{
        .site = try line(a, value, "og:site_name", 80),
        .title = try line(a, value, "og:title", 200),
        .description = try line(a, value, "og:description", 400),
        .image = image,
    };
    return if (preview.title == null and preview.description == null and image == null) null else preview;
}

/// One line without characters that hide, or that turn the direction of the text.
fn line(a: std.mem.Allocator, value: std.json.Value, name: Text, max: usize) error{OutOfMemory}!?Text {
    const field = value.object.get(name) orelse return null;
    if (field != .string) return null;
    var out: std.ArrayList(u8) = .empty;
    var it: std.unicode.Utf8Iterator = .{ .bytes = field.string, .i = 0 };
    while (it.i < field.string.len) {
        const rest = field.string[it.i..];
        const char = it.nextCodepointSlice().?;
        if (Markdown.hidden(rest)) continue;
        if (char.len == 1 and (char[0] <= ' ' or char[0] == 0x7f)) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(a, ' ');
            continue;
        }
        if (out.items.len + char.len > max) {
            try out.appendSlice(a, "…");
            break;
        }
        try out.appendSlice(a, char);
    }
    const text = std.mem.trimEnd(u8, out.items, " ");
    return if (text.len == 0) null else text;
}

test "only public web addresses may be asked about" {
    for ([_][2]Text{
        .{ "https://example.org", "https://example.org" },
        .{ "http://example.org:80/a?b=c", "http://example.org:80/a?b=c" },
        .{ "https://example.org./a", "https://example.org./a" },
        .{ "https://xn--mnchen-3ya.example/a", "https://xn--mnchen-3ya.example/a" },
        .{ "https://pad.example/doc#key=secret", "https://pad.example/doc" },
    }) |pair| try std.testing.expectEqualStrings(pair[1], address(pair[0]) orelse return error.Refused);
    for ([_]Text{
        "ftp://example.org",              "file:///etc/passwd",
        "https://",                       "https:///a",
        "http://localhost/",              "http://localhost./",
        "http://intranet/",               "http://printer.local/",
        "http://a.LOCALHOST/",            "http://metadata.google.internal/",
        "http://router.lan",              "http://1.0.0.127.in-addr.arpa/",
        "http://127.0.0.1/",              "http://127.1/",
        "http://2130706433/",             "http://0x7f000001/",
        "http://0x7f.0.0.0x1/",           "http://0177.0.0.1/",
        "http://127.0.0.1./",             "http://169.254.169.254/latest/meta-data",
        "http://192.168.1.1/",            "http://8.8.8.8/",
        "http://[::1]/",                  "http://[::ffff:127.0.0.1]/",
        "http://127。0。0。1/",
        "http://１２７.0.0.1/",
        "http://127%2e0.0.1/",            "http://a..example/",
        "https://user@example.org/",      "https://user:pass@example.org/",
        "https://example.org@127.0.0.1/", "https://example.org\\@127.0.0.1/",
        "https://example.org:22/",        "https://example.org:80/",
        "http://example.org:8080/",       "http://example.org:/",
        "https://matrix.to/#/@a:b.test",  "https://example.org/a\r\nHost: b",
    }) |url| if (address(url) != null) {
        std.debug.print("let through: {s}\n", .{url});
        return error.LetThrough;
    };
}

test "a message has a few previews, each link once and none from quotes or code" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try links(arena.allocator(),
        \\see https://a.example/x#one, [this](https://b.example/y) and https://a.example/x#two
        \\`https://code.example`
        \\> https://quoted.example
        \\
        \\http://127.0.0.1/ https://c.example https://d.example
    );
    try std.testing.expectEqual(3, found.len);
    for ([_]Text{ "https://a.example/x#one", "https://b.example/y", "https://c.example" }, found) |wanted, url| try std.testing.expectEqualStrings(wanted, url);
    try std.testing.expectEqualStrings("a.example", host(found[0]));
}

test "a preview is bounded text, and its picture comes from the homeserver only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [500][2]u8 = @splat("é".*);
    const full = (try parse(a, try std.mem.concat(a, u8, &.{ "{\"og:title\":\" A\\n\\u202etitle \",\"og:site_name\":7,\"og:description\":\"", std.mem.asBytes(&long), "\",\"og:image\":\"mxc://matrix.test/a\",\"og:image:width\":1e999}" }))).?;
    try std.testing.expectEqualStrings("A title", full.title.?);
    try std.testing.expect(full.site == null and full.description.?.len <= 403 and std.unicode.utf8ValidateSlice(full.description.?));
    try std.testing.expectEqualStrings("mxc://matrix.test/a", full.image.?.bytes);
    const tracked = (try parse(a, "{\"og:title\":\"b\",\"og:image\":\"https://tracker.example/pixel.png\"}")).?;
    try std.testing.expect(tracked.image == null);
    for ([_]Text{ "{}", "[]", "", "{\"og:title\":\"  \"}", "{\"og:site_name\":\"only\"}" }) |empty| try std.testing.expect(try parse(a, empty) == null);
}
