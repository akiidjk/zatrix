//! Tells the room that this device is in the call, for as long as it is. The server holds a leave that it
//! sends by itself once this stops putting it off, so a crash does not leave a ghost behind.
//!
//! The state machine asks for one request at a time and reads no clock. `perform` makes the request, on the
//! thread of the worker.
const std = @import("std");
const matrix = @import("matrix");
const contracts = @import("../calls/RtcContracts.zig");
const RtcMembership = @This();
const rtc = contracts.rtc;
const delayed_events = contracts.delayed_events;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Config = struct {
    /// How long others see someone who is gone.
    disconnect_delay_ms: u64 = 20_000,
    restart_ms: u64 = 5_000,
    /// While the delayed leave watches over the membership.
    expiry_ms: u64 = 4 * std.time.ms_per_hour,
    /// Without one, only this ends the membership of a crashed client.
    unwatched_expiry_ms: u64 = 10 * std.time.ms_per_min,
    max_attempts: u8 = 5,
};

/// The most that servers keep a sticky event.
const sticky_ms = std.time.ms_per_hour;
const min_delay_ms = 2_000;
const retry_ms = 1_000;

pub const State = enum {
    idle,
    joining,
    joined,
    leaving,
    left,
    failed,
    /// The server sent the leave, and a sticky membership may not come back under the same name.
    lost,
};

pub const DelayId = struct {
    buffer: [255]u8 = undefined,
    len: u8,

    /// Null for one that no server would make.
    pub fn from(id: Text) ?DelayId {
        if (id.len == 0 or id.len > 255) return null;
        var copy: DelayId = .{ .len = @intCast(id.len) };
        @memcpy(copy.buffer[0..id.len], id);
        return copy;
    }

    pub fn text(self: *const DelayId) Text {
        return self.buffer[0..self.len];
    }
};

pub const Op = union(enum) {
    schedule: struct { delay_ms: u64 },
    join: struct { expires_ms: u64, created_ts: ?u64 },
    restart: DelayId,
    /// The delayed leave goes out now.
    send_delayed: DelayId,
    /// There was no join, so there is nothing to leave.
    cancel: DelayId,
    leave,
};

pub const Answer = union(enum) {
    ok,
    scheduled: DelayId,
    /// 404 or 409: the server has no such delayed event any more.
    gone,
    rate_limited: ?u64,
    /// With what the server allows, if it said so.
    too_long: ?u64,
    unsupported,
    refused,
    network,
};

mode: rtc.MembershipMode,
config: Config,
state: State = .idle,
has_delayed: bool,
delay_ms: u64,
delay_id: ?DelayId = null,
/// When the server sends the leave, if nothing puts it off.
leaves_at: u64 = 0,
is_member: bool = false,
/// The time of the first join, by the clock of the server once the sync told it.
created_ts: ?u64 = null,
joined_at: u64 = 0,
step: ?std.meta.Tag(Op) = null,
step_at: u64 = 0,
renew_at: ?u64 = null,
/// The older join went out just now, which cancels delayed events on some servers.
verifying: bool = false,
rejoin: bool = false,
attempts: u8 = 0,
rearms: u8 = 0,
in_flight: bool = false,

pub fn init(mode: rtc.MembershipMode, has_delayed: bool, config: Config) RtcMembership {
    return .{ .mode = mode, .config = config, .has_delayed = has_delayed, .delay_ms = config.disconnect_delay_ms };
}

fn go(self: *RtcMembership, step: std.meta.Tag(Op), at: u64) void {
    self.step = step;
    self.step_at = at;
}

fn restartMs(self: *const RtcMembership) u64 {
    return @min(self.config.restart_ms, self.delay_ms / 3);
}

fn lifetime(self: *const RtcMembership) u64 {
    if (self.mode == .sticky) return if (self.has_delayed) sticky_ms else @max(self.config.unwatched_expiry_ms, 5 * std.time.ms_per_min);
    return if (self.has_delayed) self.config.expiry_ms else self.config.unwatched_expiry_ms;
}

pub fn join(self: *RtcMembership, now_ms: u64) void {
    self.* = .init(self.mode, self.has_delayed, self.config);
    self.state = .joining;
    // The older state goes out only once its end is certain. A sticky leave needs the join before it.
    self.go(if (self.mode == .legacy_state and self.has_delayed) .schedule else .join, now_ms);
}

pub fn leave(self: *RtcMembership, now_ms: u64) void {
    if (self.state != .joining and self.state != .joined) return;
    self.state = .leaving;
    self.attempts = 0;
    self.renew_at = null;
    if (!self.in_flight) self.stepOut(now_ms);
}

fn stepOut(self: *RtcMembership, now_ms: u64) void {
    if (self.delay_id != null) return self.go(if (self.is_member) .send_delayed else .cancel, now_ms);
    if (self.is_member) return self.go(.leave, now_ms);
    self.finish(.left);
}

fn finish(self: *RtcMembership, state: State) void {
    self.state = state;
    self.step = null;
    self.renew_at = null;
}

/// Stops all timers. The delayed leave on the server stays, and soon goes out.
pub fn abandon(self: *RtcMembership) void {
    self.* = .init(self.mode, self.has_delayed, self.config);
}

/// The next request, once it is due. `complete` has to follow before there is another.
pub fn next(self: *RtcMembership, now_ms: u64) ?Op {
    if (self.in_flight or now_ms < (self.nextDeadline() orelse return null)) return null;
    if (self.renew_at) |at| if (at <= now_ms) {
        self.renew_at = null;
        self.go(.join, now_ms);
    };
    const op: Op = switch (self.step.?) {
        .schedule => .{ .schedule = .{ .delay_ms = self.delay_ms } },
        // The time counts from the first join.
        .join => .{ .join = .{ .created_ts = self.created_ts, .expires_ms = self.lifetime() + if (self.created_ts) |created| now_ms -| @min(created, self.joined_at) else 0 } },
        .restart => .{ .restart = self.delay_id.? },
        .send_delayed => .{ .send_delayed = self.delay_id.? },
        .cancel => .{ .cancel = self.delay_id.? },
        .leave => .leave,
    };
    self.in_flight = true;
    return op;
}

pub fn nextDeadline(self: *const RtcMembership) ?u64 {
    if (self.in_flight) return null;
    const step = if (self.step != null) self.step_at else return self.renew_at;
    return @min(step, self.renew_at orelse step);
}

pub fn complete(self: *RtcMembership, op: Op, answer: Answer, now_ms: u64) void {
    if (!self.in_flight) return;
    self.in_flight = false;
    const step = std.meta.activeTag(op);
    if (self.state == .leaving) return self.completeLeaving(step, answer, now_ms);
    switch (answer) {
        .rate_limited, .network => {
            self.attempts +|= 1;
            const wait = (if (answer == .rate_limited) answer.rate_limited else null) orelse @as(u64, retry_ms) << @min(self.attempts - 1, 4);
            // The delayed leave does not wait, so neither does what puts it off.
            if (step == .restart) return self.go(.restart, now_ms + @min(@max(wait, retry_ms), std.time.ms_per_min));
            if (self.attempts < self.config.max_attempts) return self.go(step, now_ms + @max(wait, retry_ms));
            self.attempts = 0;
            return if (step == .schedule) self.goUnwatched(now_ms) else self.finish(.failed);
        },
        else => self.attempts = 0,
    }
    switch (step) {
        .schedule => switch (answer) {
            .scheduled => |id| {
                self.delay_id = id;
                self.leaves_at = now_ms + self.delay_ms;
                if (!self.is_member or self.rejoin) return self.go(.join, now_ms);
                self.go(.restart, now_ms + self.restartMs());
            },
            .too_long => |max| {
                // Not every server says how long is allowed.
                self.delay_ms = if (max) |ms| @min(ms, self.delay_ms - 1) else self.delay_ms / 2;
                if (self.delay_ms < min_delay_ms) return self.goUnwatched(now_ms);
                self.go(.schedule, now_ms);
            },
            else => self.goUnwatched(now_ms),
        },
        .join => switch (answer) {
            .ok => {
                if (!self.is_member) self.joined_at = now_ms;
                self.is_member = true;
                self.rejoin = false;
                self.state = .joined;
                self.renew_at = now_ms + self.lifetime() / 2;
                self.verifying = self.mode == .legacy_state;
                if (self.delay_id != null) return self.go(.restart, now_ms);
                if (self.has_delayed) return self.go(.schedule, now_ms);
                self.step = null;
            },
            else => self.finish(.failed),
        },
        .restart => switch (answer) {
            .ok => {
                self.rearms = 0;
                self.verifying = false;
                self.leaves_at = now_ms + self.delay_ms;
                self.go(.restart, now_ms + self.restartMs());
            },
            .gone => {
                self.delay_id = null;
                // It did not go away by itself, but went out: others see that this device left.
                const has_left = !self.verifying or now_ms >= self.leaves_at;
                self.verifying = false;
                if (has_left and self.mode == .sticky) return self.finish(.lost);
                self.rejoin = has_left;
                self.rearms += 1;
                if (self.rearms > self.config.max_attempts) return self.goUnwatched(now_ms);
                self.go(.schedule, now_ms + retry_ms * @as(u64, self.rearms - 1));
            },
            else => self.goUnwatched(now_ms),
        },
        .send_delayed, .cancel, .leave => unreachable, // Only while leaving.
    }
}

/// Without a delayed leave the membership gets a short life, and is renewed.
fn goUnwatched(self: *RtcMembership, now_ms: u64) void {
    self.has_delayed = false;
    self.delay_id = null;
    self.go(.join, now_ms);
}

fn completeLeaving(self: *RtcMembership, step: std.meta.Tag(Op), answer: Answer, now_ms: u64) void {
    switch (step) {
        .schedule => if (answer == .scheduled) {
            self.delay_id = answer.scheduled;
        },
        // It may have arrived even if the answer did not.
        .join => if (answer == .ok or answer == .network) {
            self.is_member = true;
        },
        .restart => if (answer == .gone) {
            self.delay_id = null;
        },
        .send_delayed, .cancel, .leave => switch (answer) {
            .ok => return self.finish(.left),
            .network, .rate_limited => {
                self.attempts += 1;
                const wait = if (answer == .rate_limited) answer.rate_limited orelse retry_ms else retry_ms;
                if (self.attempts < self.config.max_attempts) return self.go(step, now_ms + wait);
                // What the server still holds will do it.
                return self.finish(.left);
            },
            else => {
                if (step != .send_delayed) return self.finish(.left);
                self.delay_id = null;
            },
        },
    }
    self.stepOut(now_ms);
}

/// Everything about the membership that stays the same while it lasts.
pub const Profile = struct {
    mode: rtc.MembershipMode,
    delayed: ?delayed_events.Mode,
    sticky: ?delayed_events.Mode,
    room_id: Text,
    user_id: Text,
    device_id: Text,
    slot_id: Text,
    member_id: Text,
    transport: rtc.LiveKit,

    fn eventType(self: Profile) Text {
        return switch (self.mode) {
            .legacy_state => contracts.names.legacy_member_type,
            .sticky => contracts.names.member_type,
        };
    }
};

/// Makes one request and says how it went.
pub fn perform(io: std.Io, http: *matrix.HttpClient, allocator: Allocator, session: *const matrix.auth.Session, profile: Profile, op: Op) contracts.Error!Answer {
    return attempt(io, http, allocator, session, profile, op) catch |err| switch (err) {
        // The room, the device or the transport has a name that no server takes.
        error.InvalidRtc => .refused,
        else => |e| e,
    };
}

fn attempt(io: std.Io, http: *matrix.HttpClient, allocator: Allocator, session: *const matrix.auth.Session, profile: Profile, op: Op) (contracts.Error || rtc.EncodeError)!Answer {
    const answer = try request(io, http, allocator, session, profile, op);
    if (answer != .unsupported or profile.delayed != .msc4140) return answer;
    // The server lists the feature under the same name for its older form, which has other paths.
    var older = profile;
    older.delayed = .legacy_query;
    return request(io, http, allocator, session, older, op);
}

fn request(io: std.Io, http: *matrix.HttpClient, allocator: Allocator, session: *const matrix.auth.Session, profile: Profile, op: Op) (contracts.Error || rtc.EncodeError)!Answer {
    switch (op) {
        .schedule => |schedule| {
            const content = try contentOf(allocator, profile, op);
            defer allocator.free(content);
            const key = if (profile.mode == .legacy_state) try rtc.legacyStateKeyAlloc(allocator, profile.user_id, profile.device_id, "") else null;
            defer if (key) |text| allocator.free(text);
            var outcome = try delayed_events.schedule(http, allocator, session, .{
                .mode = profile.delayed orelse return .unsupported,
                .room_id = profile.room_id,
                .event_type = profile.eventType(),
                .transaction_id = &matrix.send.newTransactionId(io),
                .content_json = content,
                .state_key = key,
                .delay_ms = schedule.delay_ms,
                .sticky_duration_ms = if (profile.mode == .sticky) sticky_ms else null,
            }, .{});
            defer outcome.deinit(allocator);
            return switch (outcome) {
                .delay_id => |id| .{ .scheduled = DelayId.from(id) orelse return .unsupported },
                .failed => |failure| answerOf(failure, true),
            };
        },
        .restart, .send_delayed, .cancel => |id| {
            var outcome = try delayed_events.manage(http, allocator, session, profile.delayed orelse return .unsupported, id.text(), switch (op) {
                .restart => .restart,
                .send_delayed => .send,
                else => .cancel,
            }, .{});
            defer outcome.deinit(allocator);
            return if (outcome == .failed) answerOf(outcome.failed, true) else .ok;
        },
        .join, .leave => {
            // The sync can be behind, and nothing in plain text may get into an encrypted room.
            if (op == .join) switch (try encryptionOf(http, allocator, session, profile.room_id)) {
                .none => {},
                .encrypted => return .refused,
                .unknown => return .network,
            };
            const content = try contentOf(allocator, profile, op);
            defer allocator.free(content);
            if (profile.mode == .sticky) {
                var outcome = try contracts.sticky.sendEvent(http, allocator, session, profile.sticky orelse return .refused, profile.room_id, contracts.names.member_type, &matrix.send.newTransactionId(io), content, if (op == .join) op.join.expires_ms else sticky_ms);
                defer outcome.deinit(allocator);
                return if (outcome == .failed) answerOf(outcome.failed, false) else .ok;
            }
            const key = try rtc.legacyStateKeyAlloc(allocator, profile.user_id, profile.device_id, "");
            defer allocator.free(key);
            var outcome = try matrix.rooms.putState(http, allocator, session, .{ .room_id = profile.room_id, .event_type = contracts.names.legacy_member_type, .state_key = key, .content = content }, .{});
            defer outcome.deinit(allocator);
            return if (outcome == .failed) answerOf(outcome.failed, false) else .ok;
        },
    }
}

fn encryptionOf(http: *matrix.HttpClient, allocator: Allocator, session: *const matrix.auth.Session, room_id: Text) contracts.Error!@import("../calls/RtcKeys.zig").Encryption {
    var outcome = try matrix.rooms.getState(http, allocator, session, .{ .room_id = room_id, .event_type = "m.room.encryption" }, .{});
    defer outcome.deinit(allocator);
    if (outcome == .content) return .encrypted;
    if (outcome.failed != .matrix_error) return .unknown;
    const err = outcome.failed.matrix_error.value;
    return if (err.status == 404 and std.mem.eql(u8, err.errcode, "M_NOT_FOUND")) .none else .unknown;
}

fn contentOf(allocator: Allocator, profile: Profile, op: Op) rtc.EncodeError![]u8 {
    const transports: []const rtc.LiveKit = &.{profile.transport};
    return rtc.membershipJsonAlloc(allocator, switch (profile.mode) {
        .legacy_state => if (op == .join) .{ .legacy_join = .{ .device_id = profile.device_id, .member_id = profile.member_id, .created_ts = op.join.created_ts, .expires_ms = op.join.expires_ms, .transports = transports } } else .legacy_leave,
        .sticky => if (op == .join)
            .{ .sticky_join = .{ .slot_id = profile.slot_id, .member_id = profile.member_id, .user_id = profile.user_id, .device_id = profile.device_id, .transports = transports } }
        else
            .{ .sticky_leave = .{ .slot_id = profile.slot_id, .member_id = profile.member_id, .reason = if (op == .schedule) "delayed_leave" else "leave" } },
    });
}

/// `is_delayed` for the endpoints of delayed events, where a missing one means something.
fn answerOf(failure: anytype, is_delayed: bool) Answer {
    switch (failure) {
        .matrix_error => |err| {
            const code = err.value.errcode;
            if (err.value.status == 429) return .{ .rate_limited = err.value.retry_after_ms };
            if (is_delayed) {
                if (std.mem.eql(u8, code, "M_UNRECOGNIZED")) return .unsupported;
                if (std.mem.eql(u8, code, "M_DELAY_TOO_LARGE") or std.mem.eql(u8, code, "ORG.MATRIX.MSC4140_DELAY_TOO_LARGE")) return .{ .too_long = null };
                // Synapse before 1.157.
                if (err.value.raw.object.get("org.matrix.msc4140.errcode")) |older| if (older == .string and std.mem.eql(u8, older.string, "M_MAX_DELAY_EXCEEDED")) {
                    const max = err.value.raw.object.get("org.matrix.msc4140.max_delay") orelse return .{ .too_long = null };
                    return .{ .too_long = switch (max) {
                        .integer => |ms| std.math.cast(u64, ms),
                        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
                        else => null,
                    } };
                };
                if (err.value.status == 404 or err.value.status == 409) return .gone;
            }
            return if (err.value.status >= 500) .network else .refused;
        },
        .http_status => |status| return switch (status.status) {
            429 => .{ .rate_limited = null },
            404, 405 => if (is_delayed) .unsupported else .refused,
            409 => if (is_delayed) .gone else .refused,
            400...403 => .refused,
            else => .network,
        },
        .transport => return .network,
        else => return .refused,
    }
}
