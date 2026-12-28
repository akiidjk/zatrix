//! Requests that change the password of the account, its email addresses and phone numbers, or end it.
//! A server with OAuth 2.0 does all of that on its own page, so `Devices.Account` has to be `legacy`
//! before one is sent.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const Devices = @import("Devices.zig");
const i18n = @import("../i18n.zig");
const uia = matrix.uia;
const Session = matrix.auth.Session;
const Text = []const u8;

pub const ChangePassword = struct {
    new_password: Text,
    /// Signs out the other devices.
    logout_devices: bool = true,
    /// Answers the last `Devices.Challenge`. Null at first.
    auth: ?uia.UiaAuth = null,
};

pub const Deactivate = struct {
    /// Hides the messages of the user from whoever joins their rooms later.
    erase: bool = false,
    /// As in `ChangePassword`.
    auth: ?uia.UiaAuth = null,
};

/// Asks the server to send a message to an address, which proves that it belongs to the user.
pub const ProveContact = struct {
    contact: union(enum) {
        email: Text,
        /// The country, as two uppercase letters, says how to read the number.
        phone: struct { country: Text, number: Text },
    },
    /// Of the request that this one repeats. Null to make one.
    client_secret: ?Text = null,
    /// Another message is sent only if this grew.
    send_attempt: u64 = 1,
};

/// What `AddContact` needs once the user did what the message says.
pub const Validation = struct {
    client_secret: Text,
    sid: Text,
    /// Takes the code of the message. Null if there is none to enter here.
    submit_url: ?Text = null,
};

pub const AddContact = struct {
    validation: Validation,
    /// Null for none, or if the server has it.
    code: ?Text = null,
    /// As in `ChangePassword`.
    auth: ?uia.UiaAuth = null,
};

pub const RemoveContact = struct { medium: Text, address: Text };

/// Why the session is over after `Action.Outcome.deactivated`.
pub fn farewell(unbound: matrix.account.UnbindResult) Text {
    return switch (unbound) {
        .success, .unknown => i18n.mark("Your account is deactivated, and you are signed out."),
        .@"no-support" => i18n.mark("Your account is deactivated, and you are signed out. An email address or phone number may still be linked to it on an identity server."),
    };
}

/// Runs a request about the account, or returns null if `request` is another kind.
pub fn run(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const Session, request: *Action.Request) !?Action.Outcome {
    switch (request.*) {
        .change_password => |*r| while (true) switch (try matrix.account.changePassword(http, a, session, .{ .new_password = r.new_password, .logout_devices = r.logout_devices, .auth = r.auth }, .{})) {
            .changed => return .done,
            .uia_required => |challenge| switch (try Devices.answer(a, session.base_url, challenge, r.auth)) {
                .again => |auth| r.auth = auth,
                .ask => |ask| return .{ .challenge = ask },
            },
            .failed => |reason| {
                var failure = Devices.uiaFailure(io, &r.auth, reason);
                // Synapse has a code of its own for each rule, like `M_PASSWORD_TOO_SHORT`.
                const code = Devices.errcode(reason);
                if (std.mem.eql(u8, code, "M_WEAK_PASSWORD") or std.mem.startsWith(u8, code, "M_PASSWORD_")) failure.kind = .weak_password;
                return .{ .failed = failure };
            },
        },
        .deactivate_account => |*r| while (true) switch (try matrix.account.deactivate(http, a, session, .{ .erase = r.erase, .auth = r.auth }, .{})) {
            .deactivated => |end| return .{ .deactivated = end.id_server_unbind_result },
            .uia_required => |challenge| switch (try Devices.answer(a, session.base_url, challenge, r.auth)) {
                .again => |auth| r.auth = auth,
                .ask => |ask| return .{ .challenge = ask },
            },
            .failed => |reason| return .{ .failed = Devices.uiaFailure(io, &r.auth, reason) },
        },
        .list_contacts => return switch (try matrix.account.get3pids(http, a, session, .{})) {
            .list => |found| .{ .contacts = found.threepids },
            .failed => |reason| .{ .failed = .from(reason, io) },
        },
        .prove_contact => |r| return try proveContact(io, a, http, session, r),
        .add_contact => |*r| return try addContact(io, a, http, session, r),
        .remove_contact => |r| return switch (try matrix.account.delete3pid(http, a, session, .{ .medium = r.medium, .address = r.address }, .{})) {
            .deleted => .done,
            .failed => |reason| .{ .failed = .from(reason, io) },
        },
        else => return null,
    }
}

fn proveContact(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const Session, request: ProveContact) !Action.Outcome {
    const client_secret = request.client_secret orelse made: {
        var random: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &random);
        io.random(&random);
        var hex = std.fmt.bytesToHex(random, .lower);
        defer std.crypto.secureZero(u8, &hex);
        break :made try a.dupe(u8, &hex);
    };
    const outcome = switch (request.contact) {
        .email => |email| try matrix.account.requestEmailToken(http, a, session, .{ .client_secret = client_secret, .email = email, .send_attempt = request.send_attempt }, .{}),
        .phone => |phone| try matrix.account.requestMsisdnToken(http, a, session, .{ .client_secret = client_secret, .country = phone.country, .phone_number = phone.number, .send_attempt = request.send_attempt }, .{}),
    };
    switch (outcome) {
        .token => |token| return .{
            .validation = .{
                // That of the request is wiped before this is read.
                .client_secret = try a.dupe(u8, client_secret),
                .sid = token.sid,
                .submit_url = token.submit_url,
            },
        },
        .failed => |reason| {
            var failure = contactFailure(.from(reason, io), reason);
            // The request has no token, so its answer says nothing about the session.
            failure.refreshable = false;
            failure.session_ended = false;
            return .{ .failed = failure };
        },
    }
}

fn addContact(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, session: *const Session, request: *AddContact) !Action.Outcome {
    if (request.code) |code| {
        if (try submitCode(io, a, http, request.validation, code)) |failure| return .{ .failed = failure };
        // The server takes it only once, and this request can run again with another token.
        std.crypto.secureZero(u8, @constCast(code));
        request.code = null;
    }
    while (true) switch (try matrix.account.add3pid(http, a, session, .{ .client_secret = request.validation.client_secret, .sid = request.validation.sid, .auth = request.auth }, .{})) {
        .added => return .done,
        .uia_required => |challenge| switch (try Devices.answer(a, session.base_url, challenge, request.auth)) {
            .again => |auth| request.auth = auth,
            .ask => |ask| return .{ .challenge = ask },
        },
        .failed => |reason| return .{ .failed = contactFailure(Devices.uiaFailure(io, &request.auth, reason), reason) },
    };
}

/// Sends the code to the address that the homeserver named, which can be another server: it gets no
/// access token, and its answer says nothing about the session. Null if the code is right.
fn submitCode(io: std.Io, a: std.mem.Allocator, http: *matrix.HttpClient, validation: Validation, code: Text) !?Action.Failure {
    const url = validation.submit_url orelse return null;
    const body = try std.json.Stringify.valueAlloc(a, .{ .sid = validation.sid, .client_secret = validation.client_secret, .token = code }, .{});
    const response = http.post(a, url, body, .{ .content_type = "application/json" }) catch |err| return switch (err) {
        error.Canceled, error.OutOfMemory, error.ConcurrencyUnavailable => |e| e,
        else => .{ .kind = .network, .retryable = true },
    };
    if (response.status == 429 or response.status >= 500) return .fromStatus(response.status, response.retry_after, io);
    if (response.status != 200) return .{ .kind = .wrong_code };
    const doc = matrix.parseJson(a, response.body) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .kind = .invalid_response };
    const success = if (doc.value == .object) doc.value.object.get("success") else null;
    return if (success != null and success.? == .bool and success.?.bool) null else .{ .kind = .wrong_code };
}

fn contactFailure(failure: Action.Failure, reason: matrix.account.Failure) Action.Failure {
    const code = Devices.errcode(reason);
    var out = failure;
    for ([_]struct { Text, Action.Failure.Kind }{
        .{ "M_THREEPID_IN_USE", .contact_in_use },
        .{ "M_THREEPID_DENIED", .contact_denied },
        .{ "M_THREEPID_AUTH_FAILED", .contact_unproven },
    }) |entry| if (std.mem.eql(u8, code, entry[0])) {
        out.kind = entry[1];
    };
    return out;
}
