//! The notification mode of one room, read from the synced push rules and changed with the rule
//! shapes that Element uses, so that both clients agree. Rules of other clients for other things
//! stay as they are.
const std = @import("std");
const matrix = @import("matrix");
const Action = @import("Action.zig");
const push_rules = matrix.push_rules;
const Text = []const u8;

pub const Mode = enum {
    /// No rule of the room, so the account defaults apply.
    default,
    all,
    /// Mentions and keywords, which override rules match before the room rule.
    mentions,
    mute,
};

/// The rules of the account. The result lives in the arena `a`.
pub fn ruleset(a: std.mem.Allocator, store: *const matrix.SyncStore) error{OutOfMemory}!?push_rules.Ruleset {
    const raw = store.account_data.get(.{ .event_type = "m.push_rules" }) orelse return null;
    const doc = matrix.parseJson(a, raw.bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (doc.value != .object) return null;
    return push_rules.Ruleset.parse(doc.value.object.get("content") orelse return null) catch null;
}

/// The rules that the specification gives a new account, for as long as the server sent none. Only
/// those that decide about invites, mentions and messages.
pub fn defaults(a: std.mem.Allocator, own_user: Text) error{OutOfMemory}!push_rules.Ruleset {
    const sound: []const push_rules.Action = &.{ .notify, .{ .sound = "default" } };
    const body = try std.json.Stringify.valueAlloc(a, .{ .global = .{
        .override = .{
            defaultRule(".m.rule.suppress_notices", &.{}, &.{.{ .event_match = .{ .key = "content.msgtype", .pattern = "m.notice" } }}),
            defaultRule(".m.rule.invite_for_me", sound, &.{ typeIs("m.room.member"), .{ .event_match = .{ .key = "content.membership", .pattern = "invite" } }, .{ .event_match = .{ .key = "state_key", .pattern = own_user } } }),
            defaultRule(".m.rule.is_user_mention", sound, &.{.{ .event_property_contains = .{ .key = "content.m\\.mentions.user_ids", .value = .{ .string = own_user } } }}),
            defaultRule(".m.rule.suppress_edits", &.{}, &.{.{ .event_property_is = .{ .key = "content.m\\.relates_to.rel_type", .value = .{ .string = "m.replace" } } }}),
        },
        .underride = .{
            defaultRule(".m.rule.encrypted_room_one_to_one", sound, &.{ .{ .room_member_count = "2" }, typeIs("m.room.encrypted") }),
            defaultRule(".m.rule.room_one_to_one", sound, &.{ .{ .room_member_count = "2" }, typeIs("m.room.message") }),
            defaultRule(".m.rule.message", &.{.notify}, &.{typeIs("m.room.message")}),
            defaultRule(".m.rule.encrypted", &.{.notify}, &.{typeIs("m.room.encrypted")}),
        },
    } }, .{});
    const doc = matrix.parseJson(a, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    return push_rules.Ruleset.parse(doc.value) catch unreachable;
}

fn typeIs(event_type: Text) push_rules.Condition {
    return .{ .event_match = .{ .key = "type", .pattern = event_type } };
}

const DefaultRule = struct { rule_id: Text, default: bool = true, enabled: bool = true, actions: []const push_rules.Action, conditions: []const push_rules.Condition };

fn defaultRule(id: Text, actions: []const push_rules.Action, conditions: []const push_rules.Condition) DefaultRule {
    return .{ .rule_id = id, .actions = actions, .conditions = conditions };
}

pub fn mode(rules: push_rules.Ruleset, room_id: Text) Mode {
    var overrides = rules.iterator(.override);
    while (overrides.next()) |rule| if (rule.enabled and mutes(rule, room_id)) return .mute;
    var room = rules.iterator(.room);
    while (room.next()) |rule| {
        if (rule.enabled and std.mem.eql(u8, rule.rule_id, room_id)) return if (rule.actions.notify()) .all else .mentions;
    }
    return .default;
}

/// A rule of the user that silences exactly this room.
fn mutes(rule: push_rules.Rule, room_id: Text) bool {
    if (rule.default or rule.actions.notify()) return false;
    var conditions = rule.conditions();
    const first = conditions.next() orelse return false;
    if (conditions.next() != null or first != .event_match) return false;
    return std.mem.eql(u8, first.event_match.key, "room_id") and std.mem.eql(u8, first.event_match.pattern, room_id);
}

/// Sends the requests that give `room_id` the mode `target`. The next sync brings the rules.
pub fn set(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    store: *const matrix.SyncStore,
    room_id: Text,
    target: Mode,
) !Action.Outcome {
    const sender: Sender = .{ .io = io, .a = a, .http = http, .session = session };
    const own_override: push_rules.RuleRef = .{ .kind = .override, .rule_id = room_id };
    const room_rule: push_rules.RuleRef = .{ .kind = .room, .rule_id = room_id };
    switch (target) {
        .mute => {
            const condition: push_rules.Condition = .{ .event_match = .{ .key = "room_id", .pattern = room_id } };
            // The mute comes first, so that no step leaves the room louder.
            if (try sender.check(push_rules.put(http, a, session, .{ .kind = .override, .rule_id = room_id, .actions = &.{}, .conditions = &.{condition} }, .{}))) |failed| return failed;
            if (try sender.check(push_rules.setEnabled(http, a, session, own_override, true, .{}))) |failed| return failed;
            if (try sender.remove(room_rule)) |failed| return failed;
            return .done;
        },
        .all, .mentions => {
            const actions: []const push_rules.Action = if (target == .all) &.{ .notify, .{ .sound = "default" } } else &.{};
            if (try sender.check(push_rules.put(http, a, session, .{ .kind = .room, .rule_id = room_id, .actions = actions }, .{}))) |failed| return failed;
            if (try sender.check(push_rules.setEnabled(http, a, session, room_rule, true, .{}))) |failed| return failed;
        },
        .default => if (try sender.remove(room_rule)) |failed| return failed,
    }

    // Leaves mute: the own rule, which the store may not show yet, and any other that mutes only
    // this room. A rule with the room ID that does something else belongs to another client.
    var other_use = false;
    if (try ruleset(a, store)) |rules| {
        var overrides = rules.iterator(.override);
        while (overrides.next()) |rule| {
            if (std.mem.eql(u8, rule.rule_id, room_id)) {
                other_use = !mutes(rule, room_id);
            } else if (mutes(rule, room_id) and !std.mem.startsWith(u8, rule.rule_id, ".")) {
                if (try sender.remove(.{ .kind = .override, .rule_id = rule.rule_id })) |failed| return failed;
            }
        }
    }
    if (!other_use) if (try sender.remove(own_override)) |failed| return failed;
    return .done;
}

const Sender = struct {
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,

    /// The outcome to return if the request failed.
    fn check(self: Sender, result: anytype) !?Action.Outcome {
        return switch (try result) {
            .done => null,
            .failed => |reason| .{ .failed = .from(reason, self.io) },
        };
    }

    /// A rule that is already gone is removed.
    fn remove(self: Sender, ref: push_rules.RuleRef) !?Action.Outcome {
        const outcome = try self.check(push_rules.delete(self.http, self.a, self.session, ref, .{})) orelse return null;
        return if (outcome.failed.kind == .not_found) null else outcome;
    }
};
