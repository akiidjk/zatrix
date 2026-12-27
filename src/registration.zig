const std = @import("std");
const i18n = @import("i18n.zig");
const matrix = @import("matrix");
const auth = matrix.auth;
const policy: auth.SchemePolicy = .allow_loopback_http;

const taken = i18n.mark("That username is already taken.");
const unsupported = i18n.mark("Finish registration on the server's website.");

fn failure(err: anytype) []const u8 {
    switch (err) {
        .invalid_base_url, .insecure_base_url => return i18n.mark("Enter a valid HTTPS homeserver URL."),
        .matrix_error => |e| {
            const code = e.value.errcode;
            if (std.mem.eql(u8, code, "M_USER_IN_USE")) return taken;
            if (std.mem.eql(u8, code, "M_INVALID_USERNAME") or std.mem.eql(u8, code, "M_EXCLUSIVE")) return i18n.mark("Choose a different username.");
            if (std.mem.eql(u8, code, "M_WEAK_PASSWORD")) return i18n.mark("Choose a stronger password.");
            if (e.value.status == 429) return i18n.mark("Too many attempts. Try again later.");
            if (e.value.status == 403) return i18n.mark("Registration is not allowed on this server.");
            if (e.value.status == 404) return unsupported;
        },
        else => {},
    }
    return i18n.mark("Could not complete registration.");
}

pub const Outcome = union(enum) { success: auth.Session, failure: []const u8 };

pub fn create(client: *matrix.HttpClient, gpa: std.mem.Allocator, io: std.Io, server: []const u8, user: []const u8, password: []const u8, token: []const u8) !Outcome {
    const deadline = matrix.HttpClient.default_timeout.toDeadline(io);
    var check = try auth.checkUsernameAvailable(client, gpa, server, user, .{ .scheme_policy = policy, .timeout = deadline });
    defer check.deinit(gpa);
    switch (check) {
        .available => |ok| if (!ok) return .{ .failure = taken },
        .failed => |err| if (!check.legacyAuthUnsupported() and !(err == .http_status and err.http_status.status == 404)) return .{ .failure = failure(err) },
    }

    var request: auth.RegisterRequest = .{ .username = user, .password = password, .initial_device_display_name = "Zatrix", .refresh_token = true };
    const options: auth.RegisterOptions = .{ .scheme_policy = policy, .timeout = deadline };
    var result = try auth.register(client, gpa, server, request, options);
    defer result.deinit(gpa);
    var sent_token = false;
    var sent_dummy = false;
    while (true) switch (result) {
        .authenticated => |session| return .{ .success = try auth.Session.fromLogin(gpa, server, policy, session) },
        .registered => return .{ .failure = i18n.mark("Account created. Sign in to continue.") },
        .failed => |err| return .{ .failure = failure(err) },
        .uia_required => |challenge| {
            switch (nextStage(challenge, token.len > 0, sent_token, sent_dummy)) {
                .token => {
                    request.auth = .{ .registration_token = .{ .token = token, .session = challenge.session } };
                    sent_token = true;
                },
                .dummy => {
                    request.auth = .{ .dummy = .{ .session = challenge.session } };
                    sent_dummy = true;
                },
                .missing_token => return .{ .failure = i18n.mark("A registration token is required.") },
                .rejected => return .{ .failure = i18n.mark("The server rejected verification.") },
                .unsupported => return .{ .failure = unsupported },
            }
            // The request borrows the current challenge's session until register returns.
            const next = try auth.register(client, gpa, server, request, options);
            result.deinit(gpa);
            result = next;
        },
    };
}

const Stage = enum { token, dummy, missing_token, rejected, unsupported };

fn nextStage(challenge: matrix.uia.UiaChallenge, has_token: bool, sent_token: bool, sent_dummy: bool) Stage {
    if (challenge.errcode != null or sent_dummy) return .rejected;
    const combined = challenge.supportsFlow(&.{ "m.login.registration_token", "m.login.dummy" });
    if (sent_token) {
        if (combined and challenge.isStageCompleted("m.login.registration_token")) return .dummy;
        return .rejected;
    }
    const token_flow = combined or challenge.supportsFlow(&.{"m.login.registration_token"});
    if (has_token and token_flow) return .token;
    if (challenge.supportsFlow(&.{"m.login.dummy"})) return .dummy;
    return if (token_flow) .missing_token else .unsupported;
}

test "choose only supported verification flows and honor an explicit token" {
    const parse = matrix.uia.parseUiaChallenge;
    const alloc = std.testing.allocator;
    var both = try parse(alloc,
        \\{"flows":[{"stages":["m.login.dummy"]},{"stages":["m.login.registration_token","m.login.dummy"]}]}
    , 1024);
    defer both.deinit(alloc);
    try std.testing.expect(nextStage(both, true, false, false) == .token);
    try std.testing.expect(nextStage(both, false, false, false) == .dummy);
    try std.testing.expect(nextStage(both, true, true, false) == .rejected);
    var terms = try parse(alloc,
        \\{"flows":[{"stages":["m.login.terms","m.login.dummy"]}]}
    , 1024);
    defer terms.deinit(alloc);
    try std.testing.expect(nextStage(terms, false, false, false) == .unsupported);
}
