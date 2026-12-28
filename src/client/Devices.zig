//! The devices of the account as the server lists them, and the requests that rename and remove them.
//! What is known about their encryption keys comes from `Crypto`.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const session_mod = @import("../session.zig");
const uia = matrix.uia;
const Session = matrix.auth.Session;
const Text = []const u8;

pub const Remove = struct {
    /// Never the device of the session: the worker refuses the whole request then.
    device_ids: []const Text,
    /// Answers the last `Challenge`. Null at first.
    auth: ?uia.UiaAuth = null,
};

/// How the account is managed.
pub const Account = union(enum) {
    /// The homeserver has no OAuth 2.0, so devices are removed with `Remove`.
    legacy,
    /// Devices are removed on the page of the account, never with `Remove`.
    oauth: matrix.oauth.AuthMetadata,
    /// It has OAuth 2.0, but its metadata cannot be used.
    oauth_unusable,
};

/// What the server wants before it does what was asked.
pub const Challenge = struct {
    session: ?Text,
    stage: union(enum) {
        password,
        /// Finished on this page. `UiaAuth.session_only` continues.
        browser: Text,
        unsupported,
    },
    /// The last answer did not finish its stage.
    refused: bool,
};

/// Runs a request about the own devices, or returns null if `request` is another kind.
pub fn run(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const Session, request: *Action.Request) !?Action.Outcome {
    switch (request.*) {
        .list_server_devices => return switch (try matrix.devices.list(http, a, session, .{})) {
            .list => |found| .{ .server_devices = found.devices },
            .failed => |reason| .{ .failed = .from(reason, io) },
        },
        .find_account => return try findAccount(io, a, http, session),
        .rename_device => |r| switch (try matrix.devices.rename(http, a, session, r.device_id, r.name, .{})) {
            .done => return .done,
            .failed => |reason| {
                var failure: Action.Failure = .from(reason, io);
                // Only this code says that the device is gone. A server without the endpoint sends a 404 too.
                if (failure.kind == .not_found and !std.mem.eql(u8, errcode(reason), "M_NOT_FOUND")) failure.kind = .invalid_request;
                return .{ .failed = failure };
            },
        },
        .device_exists => |r| return switch (try matrix.devices.exists(http, a, session, r.device_id, .{})) {
            .exists => |exists| .{ .exists = exists },
            .failed => |reason| .{ .failed = .from(reason, io) },
        },
        .remove_devices => |*r| return try remove(io, a, http, session, r),
        else => return null,
    }
}

pub fn errcode(reason: matrix.rooms.Failure) Text {
    return if (reason == .matrix_error) reason.matrix_error.value.errcode else "";
}

fn findAccount(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const Session) !Action.Outcome {
    const outcome = try matrix.oauth.getAuthMetadata(http, a, session.base_url, .{ .scheme_policy = session_mod.scheme_policy });
    if (outcome.oauthUnsupported()) return .{ .account = .legacy };
    switch (outcome) {
        .metadata => |metadata| return .{ .account = .{ .oauth = metadata } },
        .failed => |reason| {
            if (reason == .invalid_response or reason == .response_too_large) return .{ .account = .oauth_unusable };
            var failure: Action.Failure = .from(reason, io);
            // The request has no token, so its answer says nothing about the session.
            failure.refreshable = false;
            failure.session_ended = false;
            return .{ .failed = failure };
        },
    }
}

fn remove(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const Session, request: *Remove) !Action.Outcome {
    const refused: Action.Outcome = .{ .failed = .{ .kind = .invalid_request } };
    // Without the own ID, nobody can tell whether it is in the list.
    const own = session.device_id orelse return refused;
    for (request.device_ids) |id| if (std.mem.eql(u8, id, own)) return refused;

    while (true) switch (try matrix.devices.remove(http, a, session, request.device_ids, request.auth, .{})) {
        .removed => return .done,
        .uia_required => |challenge| switch (try answer(a, session.base_url, challenge, request.auth)) {
            .again => |auth| request.auth = auth,
            .ask => |ask| return .{ .challenge = ask },
        },
        .failed => |reason| return .{ .failed = uiaFailure(io, &request.auth, reason) },
    };
}

pub const Answer = union(enum) {
    /// Nothing to ask the user. Repeat the request with this.
    again: uia.UiaAuth,
    ask: Challenge,
};

/// What follows on `challenge`, which answers a request with `sent`.
pub fn answer(a: std.mem.Allocator, base_url: Text, challenge: uia.UiaChallenge, sent: ?uia.UiaAuth) error{OutOfMemory}!Answer {
    const next = try nextStage(a, base_url, challenge);
    // One that was refused is not tried again.
    if (next == .dummy and (sent == null or sent.? != .dummy)) return .{ .again = .{ .dummy = .{ .session = challenge.session } } };
    return .{
        .ask = .{
            .session = challenge.session,
            .stage = switch (next) {
                .password => .password,
                .browser => |url| .{ .browser = url },
                .dummy, .unsupported => .unsupported,
            },
            .refused = if (sent) |auth| switch (auth) {
                .password => next == .password,
                // The page was left before the end.
                .session_only => next == .browser,
                else => false,
            } else false,
        },
    };
}

/// The failure of a request that can ask for a confirmation, which `auth` answered.
pub fn uiaFailure(io: std.Io, auth: *?uia.UiaAuth, reason: matrix.rooms.Failure) Action.Failure {
    var failure: Action.Failure = .from(reason, io);
    const is_token = reason == .invalid_access_token or for ([_]Text{ "M_UNKNOWN_TOKEN", "M_MISSING_TOKEN", "M_USER_DEACTIVATED" }) |code| {
        if (std.mem.eql(u8, errcode(reason), code)) break true;
    } else false;
    // Any other 401 is about the confirmation, and must not end the session.
    if (!is_token) {
        failure.refreshable = false;
        failure.session_ended = false;
    }
    // With the new token the server is asked from the start, so a password is never sent twice.
    if (failure.refreshable) if (auth.*) |sent| {
        if (password(sent)) |bytes| std.crypto.secureZero(u8, @constCast(bytes));
        auth.* = null;
    };
    return failure;
}

/// The secret of `auth`.
pub fn password(auth: uia.UiaAuth) ?Text {
    return if (auth == .password) auth.password.password else null;
}

const Next = union(enum) { password, dummy, browser: Text, unsupported };

/// The easiest stage that brings one of the flows forward.
fn nextStage(a: std.mem.Allocator, base_url: Text, challenge: uia.UiaChallenge) error{OutOfMemory}!Next {
    var best: Next = .unsupported;
    for (0..challenge.flows.len) |index| {
        const stage = challenge.nextStageForFlow(index) orelse continue;
        if (std.mem.eql(u8, stage, "m.login.password")) return .password;
        if (std.mem.eql(u8, stage, "m.login.dummy")) {
            best = .dummy;
        } else if (best == .unsupported) {
            if (try pageOf(a, base_url, challenge, stage)) |url| best = .{ .browser = url };
        }
    }
    return best;
}

/// The page on which the user can finish `stage`: that of the account for `m.oauth`, or the fallback
/// page that the homeserver has for every stage.
fn pageOf(a: std.mem.Allocator, base_url: Text, challenge: uia.UiaChallenge, stage: Text) error{OutOfMemory}!?Text {
    const session = challenge.session orelse return null;
    if (std.mem.eql(u8, stage, "m.oauth")) if (challenge.stageParams(stage)) |params| if (params == .object) if (params.object.get("url")) |url| {
        // Anything else could start another program.
        if (url == .string and std.ascii.startsWithIgnoreCase(url.string, "https://")) return url.string;
    };
    return uia.fallbackUrlAlloc(a, base_url, session_mod.scheme_policy, stage, session) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

test "a removal asks for the password before a dummy stage, and for the browser last" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "https://matrix.example";
    for ([_]struct { Text, Next }{
        .{ "{\"flows\":[{\"stages\":[\"m.login.sso\"]},{\"stages\":[\"m.login.dummy\"]},{\"stages\":[\"m.login.password\"]}],\"session\":\"s\"}", .password },
        .{ "{\"flows\":[{\"stages\":[\"m.login.sso\"]},{\"stages\":[\"m.login.dummy\"]}],\"session\":\"s\"}", .dummy },
        // Only what is left of a flow counts.
        .{ "{\"flows\":[{\"stages\":[\"m.login.password\",\"m.login.terms\"]}],\"completed\":[\"m.login.password\"],\"session\":\"s\"}", .{ .browser = base ++ "/_matrix/client/v3/auth/m.login.terms/fallback/web?session=s" } },
        .{ "{\"flows\":[{\"stages\":[\"m.oauth\"]}],\"params\":{\"m.oauth\":{\"url\":\"https://account.example/ok\"}},\"session\":\"s\"}", .{ .browser = "https://account.example/ok" } },
        .{ "{\"flows\":[{\"stages\":[\"m.oauth\"]}],\"params\":{\"m.oauth\":{\"url\":\"file:///etc/passwd\"}},\"session\":\"s\"}", .{ .browser = base ++ "/_matrix/client/v3/auth/m.oauth/fallback/web?session=s" } },
        // Without a session, no page could be continued.
        .{ "{\"flows\":[{\"stages\":[\"m.login.sso\"]}]}", .unsupported },
        .{ "{\"flows\":[]}", .unsupported },
    }) |case| {
        const next = try nextStage(a, base, try uia.parseUiaChallenge(a, case[0], 4096));
        try std.testing.expectEqual(std.meta.activeTag(case[1]), std.meta.activeTag(next));
        if (next == .browser) try std.testing.expectEqualStrings(case[1].browser, next.browser);
    }
}
