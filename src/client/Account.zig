//! Requests that change the password of the account or end it. Matrix forbids both to a client of a
//! server with OAuth 2.0, so `Devices.Account` has to be `legacy` before one is sent.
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
        else => return null,
    }
}
