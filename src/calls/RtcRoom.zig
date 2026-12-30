//! What happens in a call, step by step: which state follows, and what the session has to do for it. It
//! does nothing by itself, and the caller tells the time.
const std = @import("std");
const i18n = @import("../i18n.zig");
const RtcRoom = @This();

pub const State = enum { idle, preview, discovering, authorizing, joining, connected, reconnecting, leaving, failed };

pub const Reason = enum {
    encryption_unavailable,
    not_in_room,
    no_permission,
    call_closed,
    no_transport,
    untrusted_transport,
    authorization_refused,
    network,
    media_failed,
    /// The media helper is missing, or what it needs of the system.
    no_media,
    membership_failed,
    kicked,
    timeout,

    pub fn text(self: Reason) []const u8 {
        return switch (self) {
            .encryption_unavailable => i18n.mark("Calls in encrypted rooms are not available yet. Zatrix does not join them without end-to-end encryption."),
            .not_in_room => i18n.mark("Join the room first."),
            .no_permission => i18n.mark("You may not take part in calls in this room."),
            .call_closed => i18n.mark("The call in this room is closed."),
            .no_transport => i18n.mark("Your homeserver offers no server for calls."),
            .untrusted_transport => i18n.mark("The call runs on a server that your homeserver does not know, so Zatrix does not connect to it."),
            .authorization_refused => i18n.mark("The server for calls refused access."),
            .network => i18n.mark("The server could not be reached."),
            .media_failed => i18n.mark("The connection for audio and video failed."),
            .no_media => i18n.mark("Zatrix found nothing on this computer that connects to group calls. On Linux it needs the WebRTC plugins of GStreamer."),
            .membership_failed => i18n.mark("The room did not accept that you join the call."),
            .kicked => i18n.mark("You were removed from the room."),
            .timeout => i18n.mark("The server took too long to answer."),
        };
    }
};

/// What the room allows, checked again at the moment of joining.
pub const Access = struct {
    in_room: bool = true,
    can_take_part: bool = true,
    is_open: bool = true,
    /// From `RtcKeys.canJoin`.
    can_encrypt: bool = true,

    pub fn refusal(self: Access) ?Reason {
        if (!self.in_room) return .not_in_room;
        if (!self.can_encrypt) return .encryption_unavailable;
        if (!self.is_open) return .call_closed;
        return if (self.can_take_part) null else .no_permission;
    }
};

pub const Input = union(enum) {
    /// The user looks at the call. Nobody else learns of it.
    open,
    cancel,
    join: Access,
    discovered,
    authorized,
    /// The SFU accepted the connection. Nothing is sent over it yet.
    media_connected,
    media_reconnecting,
    /// The connection or the helper is gone.
    media_lost,
    membership_published,
    /// The server ended the membership, and it has to start again under another name.
    membership_lost,
    leave,
    /// The room knows that this device left.
    left,
    /// What the room allows changed while the call runs.
    access_changed: Access,
    signed_out,
    failed: Reason,
    tick,
};

/// In the order in which they have to happen: first all that stops something.
pub const Effects = struct {
    stop_publication: bool = false,
    disconnect: bool = false,
    wipe_credentials: bool = false,
    stop_preview: bool = false,
    /// No more renewals. The delayed leave on the server does the rest.
    abandon_membership: bool = false,
    leave_membership: bool = false,
    discover: bool = false,
    authorize: bool = false,
    connect: bool = false,
    publish_membership: bool = false,
    enable_publication: bool = false,
};

pub const Error = error{InvalidInput};

const step_timeout_ms = 30_000;
const reconnect_timeout_ms = 60_000;
const leave_timeout_ms = 10_000;
const max_reconnects = 3;

state: State = .idle,
/// Why the call ended, or why it did not start.
reason: ?Reason = null,
deadline: ?u64 = null,
has_media: bool = false,
is_member: bool = false,
reconnects: u8 = 0,

pub fn isActive(self: *const RtcRoom) bool {
    return switch (self.state) {
        .discovering, .authorizing, .joining, .connected, .reconnecting => true,
        else => false,
    };
}

pub fn apply(self: *RtcRoom, input: Input, now_ms: u64) Error!Effects {
    switch (input) {
        .open => {
            if (self.state != .idle and self.state != .failed) return error.InvalidInput;
            self.* = .{ .state = .preview };
            return .{};
        },
        .cancel => {
            if (self.state != .preview and self.state != .failed) return if (self.isActive()) self.end(null, now_ms) else error.InvalidInput;
            self.* = .{};
            return .{ .stop_preview = true };
        },
        .join => |access| {
            if (self.state != .preview and self.state != .failed) return error.InvalidInput;
            self.reason = access.refusal();
            if (self.reason != null) return .{};
            self.* = .{ .state = .discovering, .deadline = now_ms + step_timeout_ms };
            return .{ .stop_preview = true, .discover = true };
        },
        .discovered => {
            if (self.state != .discovering) return error.InvalidInput;
            self.state = .authorizing;
            self.deadline = now_ms + step_timeout_ms;
            return .{ .authorize = true };
        },
        .authorized => switch (self.state) {
            .authorizing => {
                self.state = .joining;
                self.deadline = now_ms + step_timeout_ms;
                return .{ .connect = true, .publish_membership = true };
            },
            // The membership may have gone on, as the server knows nothing of a broken helper.
            .reconnecting => return .{ .connect = true, .publish_membership = !self.is_member },
            else => return error.InvalidInput,
        },
        .media_connected => {
            if (self.state != .joining and self.state != .reconnecting) return error.InvalidInput;
            self.has_media = true;
            return self.settle();
        },
        .membership_published => {
            if (self.state != .joining and self.state != .reconnecting and self.state != .connected) return error.InvalidInput;
            self.is_member = true;
            return self.settle();
        },
        .media_reconnecting => {
            if (self.state != .connected) return error.InvalidInput;
            self.reconnect(now_ms);
            return .{};
        },
        .media_lost, .membership_lost => {
            if (self.state != .joining and self.state != .connected and self.state != .reconnecting) return error.InvalidInput;
            if (self.reconnects >= max_reconnects) return self.end(.media_failed, now_ms);
            self.reconnects += 1;
            self.reconnect(now_ms);
            if (input == .membership_lost) self.is_member = false;
            return .{ .stop_publication = true, .disconnect = true, .wipe_credentials = true, .abandon_membership = input == .membership_lost, .authorize = true };
        },
        .leave => return if (self.isActive()) self.end(null, now_ms) else error.InvalidInput,
        .left => {
            if (self.state != .leaving) return error.InvalidInput;
            return self.finish();
        },
        .access_changed => |access| {
            const reason = access.refusal() orelse return .{};
            if (!self.isActive()) return .{};
            if (reason != .not_in_room) return self.end(reason, now_ms);
            // The server takes nothing more from this user, so there is nobody to say goodbye to.
            self.* = .{ .state = .failed, .reason = .kicked };
            return .{ .stop_publication = true, .disconnect = true, .wipe_credentials = true, .abandon_membership = true };
        },
        .signed_out => {
            self.* = .{};
            return .{ .stop_publication = true, .disconnect = true, .wipe_credentials = true, .stop_preview = true, .abandon_membership = true };
        },
        .failed => |reason| return if (self.isActive()) self.end(reason, now_ms) else error.InvalidInput,
        .tick => {
            if (now_ms < (self.deadline orelse return .{})) return .{};
            if (self.state != .leaving) return self.end(.timeout, now_ms);
            var effects = self.finish();
            effects.abandon_membership = true;
            return effects;
        },
    }
}

fn settle(self: *RtcRoom) Effects {
    if (!self.has_media or !self.is_member or self.state == .connected) return .{};
    self.state = .connected;
    self.deadline = null;
    self.reconnects = 0;
    return .{ .enable_publication = true };
}

fn reconnect(self: *RtcRoom, now_ms: u64) void {
    self.has_media = false;
    if (self.state != .reconnecting) self.deadline = now_ms + reconnect_timeout_ms;
    self.state = .reconnecting;
}

/// Stops at once what others can hear or see, and then tells them.
fn end(self: *RtcRoom, reason: ?Reason, now_ms: u64) Effects {
    self.* = .{ .state = .leaving, .reason = reason, .deadline = now_ms + leave_timeout_ms };
    return .{ .stop_publication = true, .disconnect = true, .wipe_credentials = true, .leave_membership = true };
}

fn finish(self: *RtcRoom) Effects {
    self.* = .{ .state = if (self.reason == null) .idle else .failed, .reason = self.reason };
    return .{};
}

pub fn nextDeadline(self: *const RtcRoom) ?u64 {
    return self.deadline;
}
