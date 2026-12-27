//! Makes one line of the timeline out of all events of a call. It only reads what is stored, so it
//! never answers, rings or shows a session description.
const std = @import("std");
const matrix = @import("matrix");
const Inbox = @import("../Inbox.zig");
const i18n = @import("../i18n.zig");
const DirectCall = @import("../calls/DirectCall.zig");
const calls = matrix.calls;
const CallHistory = @This();
const Text = []const u8;
const Value = std.json.Value;

pub const Status = enum {
    /// Nothing says yet how it ended.
    open,
    answered,
    ended,
    declined,
    missed,
    /// Nobody took a call of the user.
    unanswered,
    failed,
};

pub const Card = struct {
    is_outgoing: bool,
    video: bool,
    status: Status,
    /// From the answer to the end, by the clock of the server. Null if either is unknown.
    duration_ms: ?u64 = null,

    pub fn title(self: Card) Text {
        return if (self.video) i18n.mark("Video call") else i18n.mark("Voice call");
    }

    pub fn text(self: Card) Text {
        return switch (self.status) {
            .open => if (self.is_outgoing) i18n.mark("Outgoing call") else i18n.mark("Incoming call"),
            .answered => i18n.mark("Answered"),
            .ended => i18n.mark("Ended"),
            .declined => i18n.mark("Declined"),
            .missed => i18n.mark("Missed"),
            .unanswered => i18n.mark("No answer"),
            .failed => i18n.mark("Failed to connect"),
        };
    }

    /// The whole line, as an export and a screen reader have it.
    pub fn line(self: Card, a: std.mem.Allocator) error{OutOfMemory}!Text {
        const ms = self.duration_ms orelse return std.fmt.allocPrint(a, "{s}: {s}", .{ self.title(), self.text() });
        var buffer: [16]u8 = undefined;
        return std.fmt.allocPrint(a, "{s}: {s}, {s}", .{ self.title(), self.text(), duration(&buffer, ms) });
    }
};

/// Like `1:02:03` or `2:03`.
pub fn duration(buffer: *[16]u8, ms: u64) Text {
    const s = @min(ms / 1000, 999 * 3600);
    if (s < 3600) return std.fmt.bufPrint(buffer, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch unreachable;
    return std.fmt.bufPrint(buffer, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 }) catch unreachable;
}

const Facts = struct {
    caller: Text,
    answered_at: ?u64 = null,
    ended_at: ?u64 = null,
    is_answered: bool = false,
    is_rejected: bool = false,
    hangup: ?std.meta.Tag(calls.HangupReason) = null,
};

known: std.StringHashMapUnmanaged(Facts) = .empty,

/// Takes the events from the oldest to the newest. What is no call event is ignored. The text of `value`
/// has to stay.
pub fn add(self: *CallHistory, a: std.mem.Allocator, value: Value) error{OutOfMemory}!void {
    const call, const sender = parse(value) orelse return;
    const at = timeOf(value);
    if (call.body == .invite) {
        const entry = try self.known.getOrPut(a, call.call_id);
        // The ID is taken, so this is not its invite.
        if (!entry.found_existing) entry.value_ptr.* = .{ .caller = sender };
        return;
    }
    const facts = self.known.getPtr(call.call_id) orelse return;
    const from_caller = std.mem.eql(u8, sender, facts.caller);
    switch (call.body) {
        .answer => if (!from_caller and !facts.is_answered and !facts.is_rejected and facts.hangup == null) {
            facts.is_answered = true;
            facts.answered_at = at;
        },
        .reject => if (!from_caller and !facts.is_answered) {
            facts.is_rejected = true;
        },
        .hangup => |reason| if (facts.hangup == null) {
            facts.hangup = reason;
            facts.ended_at = at;
        },
        else => {},
    }
}

/// Null unless `value` is the invite that began a call.
pub fn card(self: *const CallHistory, value: Value, own_user: Text, now_ms: u64) ?Card {
    const call, const sender = parse(value) orelse return null;
    if (call.body != .invite) return null;
    const facts = self.known.get(call.call_id) orelse return null;
    if (!std.mem.eql(u8, facts.caller, sender)) return null;
    const is_outgoing = std.mem.eql(u8, sender, own_user);
    const never: Status = if (is_outgoing) .unanswered else .missed;
    const is_old = if (timeOf(value)) |at| now_ms > at +| call.body.invite.lifetime_ms else false;
    return .{
        .is_outgoing = is_outgoing,
        .video = DirectCall.offersVideo(call.body.invite.offer.sdp),
        .status = if (facts.is_rejected)
            .declined
        else if (facts.hangup) |reason| switch (reason) {
            .ice_failed, .ice_timeout, .user_media_failed => .failed,
            else => if (facts.is_answered) .ended else never,
        } else if (facts.is_answered)
            .answered
        else if (is_old) never else .open,
        .duration_ms = if (facts.is_answered and facts.ended_at != null and facts.answered_at != null) facts.ended_at.? -| facts.answered_at.? else null,
    };
}

fn parse(value: Value) ?struct { calls.Call, Text } {
    const kind = Inbox.string(value, "type") orelse return null;
    if (!std.mem.startsWith(u8, kind, "m.call.")) return null;
    const event = matrix.Event.fromValue(value) catch return null;
    const call = (calls.Call.parse(event) catch return null) orelse return null;
    return .{ call, Inbox.string(value, "sender") orelse return null };
}

fn timeOf(value: Value) ?u64 {
    return switch (Inbox.field(value, "origin_server_ts") orelse return null) {
        .integer => |ms| std.math.cast(u64, ms),
        .number_string => |digits| std.fmt.parseUnsigned(u64, digits, 10) catch null,
        else => null,
    };
}
