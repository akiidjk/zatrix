//! Bug reports and feedback for the people who make Zatrix: what goes out, and where to.
//!
//! No build has an address yet, so `send` says that and connects to nothing. A report has what the user
//! wrote and, if they allow it, facts about the program. Nothing here knows an account, a room or a
//! token, so none of those can end up in one.
const std = @import("std");
const builtin = @import("builtin");
const matrix = @import("matrix");
const build_options = @import("build_options");
const Text = []const u8;

pub const max_subject = 200;
pub const max_description = 10_000;
const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } };

pub const Config = struct {
    /// Where reports are posted as JSON, over HTTPS. Null while there is no such place.
    endpoint_url: ?Text = null,
    /// What the place asks for, as a key of its own. Never the token of a Matrix account.
    headers: []const matrix.HttpClient.Header = &.{},
    /// For the tests.
    allow_loopback_http: bool = false,
};

/// Of this build.
pub const config: Config = .{};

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
    diagnostics: ?Diagnostics = null,

    /// Whether there is something to send, and not too much.
    pub fn isValid(self: Report) bool {
        const subject = trimmed(self.subject);
        const description = trimmed(self.description);
        return subject.len > 0 and subject.len <= max_subject and description.len > 0 and description.len <= max_description;
    }
};

pub const Outcome = enum { sent, not_configured, refused, unreachable_place };

fn trimmed(text: Text) Text {
    return std.mem.trim(u8, text, " \t\r\n");
}

/// The body of the request.
pub fn payload(a: std.mem.Allocator, report: Report) error{OutOfMemory}![]u8 {
    var clean = report;
    clean.subject = trimmed(report.subject);
    clean.description = trimmed(report.description);
    return std.json.Stringify.valueAlloc(a, clean, .{ .emit_null_optional_fields = false });
}

/// Allocates in `a` and frees none of it.
pub fn send(io: std.Io, a: std.mem.Allocator, to: Config, report: Report) error{ Canceled, OutOfMemory }!Outcome {
    const url = to.endpoint_url orelse return .not_configured;
    // What the user wrote does not travel in the open.
    if (!std.mem.startsWith(u8, url, "https://") and !(to.allow_loopback_http and std.mem.startsWith(u8, url, "http://127.0.0.1:"))) return .refused;
    var http: matrix.HttpClient = .init(a, io);
    defer http.deinit();
    const response = http.post(a, url, try payload(a, report), .{
        .content_type = matrix.HttpClient.json_content_type,
        .max_body_bytes = 64 * 1024,
        .timeout = timeout,
        .headers = to.headers,
        .credential_policy = if (to.allow_loopback_http) .allow_loopback_http else .https_only,
    }) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => .unreachable_place,
    };
    return if (response.status >= 200 and response.status < 300) .sent else .refused;
}

const example: Report = .{ .kind = .bug, .subject = " The list \"jumps\" ", .description = "First line\nSecond line\n" };

test "a report has what the user wrote, and facts about the program only if they allow it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        \\{"kind":"bug","subject":"The list \"jumps\"","description":"First line\nSecond line"}
    , try payload(a, example));
    var full = example;
    full.kind = .feedback;
    full.diagnostics = .{ .version = "1.2.3", .os = "linux", .arch = "x86_64", .mode = "Debug", .encryption = true, .calls = false, .math = false };
    // All of it, so that nothing else is added without a look at this list.
    try std.testing.expectEqualStrings(
        \\{"kind":"feedback","subject":"The list \"jumps\"","description":"First line\nSecond line","diagnostics":{"version":"1.2.3","os":"linux","arch":"x86_64","mode":"Debug","encryption":true,"calls":false,"math":false}}
    , try payload(a, full));
    try std.testing.expect((Diagnostics{}).version.len > 0);
}

test "a report needs a subject and a description of a sane size" {
    try std.testing.expect(example.isValid());
    const long: [max_description + 1]u8 = @splat('a');
    for ([_]Report{
        .{ .kind = .bug, .subject = " ", .description = "x" },
        .{ .kind = .bug, .subject = "x", .description = "\n" },
        .{ .kind = .bug, .subject = long[0 .. max_subject + 1], .description = "x" },
        .{ .kind = .bug, .subject = "x", .description = &long },
    }) |bad| try std.testing.expect(!bad.isValid());
}

test "without a place to go to nothing is sent, and with one the answer counts" {
    const TestServer = @import("../session.zig").TestServer;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(null, config.endpoint_url);
    try std.testing.expectEqual(.not_configured, try send(io, a, config, example));
    try std.testing.expectEqual(.refused, try send(io, a, .{ .endpoint_url = "http://feedback.example/report", .allow_loopback_http = true }, example));

    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *TestServer, _: Text, _: Text, _: Text) TestServer.Reply {
            unreachable;
        }
    }.handle);
    defer server.deinit();
    server.request_handler = struct {
        fn handle(s: *TestServer, request: TestServer.Request) TestServer.Reply {
            const is_right = std.mem.eql(u8, request.method, "POST") and std.mem.eql(u8, request.target, "/report") and
                std.mem.eql(u8, request.auth, "Bearer place-key") and std.mem.find(u8, request.body, "\"subject\":\"The list \\\"jumps\\\"\"") != null;
            return .{ .status = if (!is_right) "400 Bad Request" else if (s.mode.load(.acquire) == 0) "202 Accepted" else "503 Service Unavailable", .body = "{}" };
        }
    }.handle;
    var url: [64]u8 = undefined;
    const to: Config = .{
        .endpoint_url = try std.fmt.allocPrint(a, "{s}/report", .{try server.baseUrl(&url)}),
        .headers = &.{.{ .name = "Authorization", .value = "Bearer place-key" }},
        .allow_loopback_http = true,
    };
    try std.testing.expectEqual(.sent, try send(io, a, to, example));
    server.mode.store(1, .release);
    try std.testing.expectEqual(.refused, try send(io, a, to, example));
    var strict = to;
    strict.allow_loopback_http = false;
    try std.testing.expectEqual(.refused, try send(io, a, strict, example));
    try std.testing.expectEqual(2, server.requests.load(.acquire));
}
