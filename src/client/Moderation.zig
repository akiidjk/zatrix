//! Moderation and basic room settings: what the focused room lets the account do, and the requests
//! that do it. Permissions are predictions from synced state, and the server decides.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const Action = @import("Action.zig");
const Inbox = @import("../Inbox.zig");
const Moderation = @This();
const ce = matrix.community_events;
const permissions = matrix.permissions;
const Decision = permissions.Decision;
const SyncStore = matrix.SyncStore;
const UserId = matrix.UserId;
const Value = std.json.Value;
const Text = []const u8;

/// The specification caps names at 255 bytes. Topics and reasons have no limit there.
pub const max_name = 255;
pub const max_topic = 1000;
pub const max_reason = 500;

/// Names the levels of a room, as Cinny does: `{"25":{"name":"Helper","color":"#2e9e6b"}}`. Servers only know the levels.
pub const role_event = "in.cinny.room.power_level_tags";
pub const max_role_name = 100;
/// More are not shown. They stay in the room.
const max_roles = 250;

/// Which roles someone has besides their highest, which is their power level: `{"levels":[25,10]}`. They
/// give no rights. The state key is the user ID without its `@`, as servers let nobody write one with the `@`
/// of someone else.
pub const member_event = "org.zatrix.room.member_roles";

/// Built-in icons that a role can show beside its name, stored in Cinny's `icon.key` field under `zatrix:`.
pub const RoleIcon = enum {
    crown,
    shield,
    star,
    bolt,
    check,
    heart,
    flame,
    code,
    pin,
    flag,

    const prefix = "zatrix:";

    pub fn key(self: RoleIcon) Text {
        return switch (self) {
            .crown => prefix ++ "crown",
            .shield => prefix ++ "shield",
            .star => prefix ++ "star",
            .bolt => prefix ++ "bolt",
            .check => prefix ++ "check",
            .heart => prefix ++ "heart",
            .flame => prefix ++ "flame",
            .code => prefix ++ "code",
            .pin => prefix ++ "pin",
            .flag => prefix ++ "flag",
        };
    }

    pub fn fromKey(text: Text) ?RoleIcon {
        const rest = std.mem.cutPrefix(u8, text, prefix) orelse return null;
        return std.meta.stringToEnum(RoleIcon, rest);
    }

    /// Only icons this version recognizes are treated as Zatrix-owned when clearing, so unknown
    /// third-party and future Zatrix icon keys stay intact on unrelated role edits.
    pub fn isOwnKey(text: Text) bool {
        return fromKey(text) != null;
    }

    pub fn label(self: RoleIcon) Text {
        return switch (self) {
            .crown => i18n.mark("Crown"),
            .shield => i18n.mark("Shield"),
            .star => i18n.mark("Star"),
            .bolt => i18n.mark("Bolt"),
            .check => i18n.mark("Check"),
            .heart => i18n.mark("Heart"),
            .flame => i18n.mark("Flame"),
            .code => i18n.mark("Code"),
            .pin => i18n.mark("Pin"),
            .flag => i18n.mark("Flag"),
        };
    }
};

/// A power level with a name. The three of the specification are always there.
pub const Role = struct {
    level: i64,
    /// Text of strangers. Null for the usual name of the level.
    name: ?Text = null,
    color: ?u24 = null,
    icon: ?RoleIcon = null,
    /// Whether the room itself describes the level.
    is_own: bool = false,
    /// Title of the parent Space when inherited from one, or null.
    from_space: ?Text = null,
    /// Whether a parent Space also defines this level (even if overridden locally).
    has_space_default: bool = false,
    /// Who is in the room and has it, also beside a higher one. None for the default level, which everyone has.
    user_ids: []const Text = &.{},
};

/// Someone with a level of their own. The others have the default one.
pub const Power = struct {
    user_id: Text,
    /// Null for a creator of a version 12 room, who outranks every level.
    level: ?i64,

    fn order(user_id: Text, item: Power) std.math.Order {
        return std.mem.order(u8, user_id, item.user_id);
    }

    fn less(_: void, x: Power, y: Power) bool {
        return std.mem.lessThan(u8, x.user_id, y.user_id);
    }
};

/// Who can join a room.
pub const Access = enum {
    public,
    /// Members of some Spaces, without an invite.
    spaces,
    /// Everyone can ask, and someone in the room decides.
    knock,
    invite,

    /// Whether rooms of this version know the rule. Older ones would lock everyone out.
    pub fn isKnown(self: Access, version: ?u8) bool {
        return switch (self) {
            .public, .invite => true,
            .knock => (version orelse 0) >= 7,
            .spaces => (version orelse 0) >= 8,
        };
    }
};

/// Who can read what was written before they joined, as in `m.room.history_visibility`.
pub const History = enum { world_readable, shared, invited, joined };

/// The levels that the settings change, each needed for something or given to someone.
pub const Threshold = enum {
    users_default,
    events_default,
    state_default,
    invite,
    kick,
    ban,
    redact,
    /// `notifications.room`, for `@room`.
    notify_room,
    /// Per-event overrides in `events`.
    reaction,
    call_member,
    room_name,
    room_avatar,
    room_topic,
    canonical_alias,
    pinned_events,
    join_rules,
    guest_access,
    history_visibility,
    power_levels,
    encryption,
    server_acl,
    tombstone,
    room_emotes,
    space_child,

    /// The Matrix event type in `events` for per-event thresholds, or null for top-level fields.
    pub fn eventType(self: Threshold) ?Text {
        return switch (self) {
            .reaction => "m.reaction",
            .call_member => "org.matrix.msc3401.call.member",
            .room_name => "m.room.name",
            .room_avatar => "m.room.avatar",
            .room_topic => "m.room.topic",
            .canonical_alias => "m.room.canonical_alias",
            .pinned_events => "m.room.pinned_events",
            .join_rules => "m.room.join_rules",
            .guest_access => "m.room.guest_access",
            .history_visibility => "m.room.history_visibility",
            .power_levels => "m.room.power_levels",
            .encryption => "m.room.encryption",
            .server_acl => "m.room.server_acl",
            .tombstone => "m.room.tombstone",
            .room_emotes => Inbox.Emotes.room_types[1],
            .space_child => "m.space.child",
            else => null,
        };
    }

    pub fn isState(self: Threshold) bool {
        return self != .reaction;
    }

    pub fn appliesTo(self: Threshold, is_space: bool) bool {
        return switch (self) {
            .space_child => is_space,
            .pinned_events, .guest_access, .encryption, .reaction, .call_member, .notify_room => !is_space,
            else => true,
        };
    }

    fn of(self: Threshold, levels: ce.PowerLevels) i64 {
        return switch (self) {
            .users_default => levels.users_default orelse 0,
            .events_default => levels.events_default orelse 0,
            .state_default => levels.state_default orelse 50,
            .invite => levels.inviteLevel(),
            .kick => levels.kickLevel(),
            .ban => levels.banLevel(),
            .redact => levels.redactLevel(),
            .notify_room => levels.notificationLevel("room").?,
            .call_member => levels.events.get("org.matrix.msc3401.call.member") orelse
                levels.events.get("m.call.member") orelse
                levels.events.get("m.rtc.member") orelse
                levels.state_default orelse 50,
            else => levels.eventLevel(self.eventType().?, self.isState()),
        };
    }
};

pub const LevelChange = struct { threshold: Threshold, level: i64 };

/// What canonical JSON can hold.
pub const max_level = (1 << 53) - 1;

pub const Levels = struct {
    /// Indexed by `Threshold`.
    values: [std.enums.values(Threshold).len]i64,
    /// Of the account. The most there is for a creator of a version 12 room.
    own: i64,
};

/// What the side panel shows. Only this is checked, never every member.
pub const Focus = struct { room_id: Text, user_id: ?Text = null, bans: bool = false };

/// How much of a room a user wrote, as far as this device has the history. One request reads one part.
pub const Activity = struct {
    /// Deleted ones too. The kind of a message that cannot be decrypted is unknown, so it counts.
    messages: u64 = 0,
    first_ms: ?u64 = null,
    last_ms: ?u64 = null,
    /// The oldest event read so far.
    before: ?i64 = null,
    done: bool = false,
};

pub const CountMessages = struct { room_id: Text, user_id: Text, so_far: Activity = .{} };

/// Few enough to not hold back the sync.
const count_page = 2000;

/// Goes on where `request.so_far` stopped.
pub fn countMessages(io: std.Io, db: *Store, request: CountMessages) !Action.Outcome {
    const gpa = std.heap.c_allocator;
    var out = request.so_far;
    var rows = db.timeline(gpa, request.room_id, out.before, count_page) catch return .{ .failed = .{ .kind = .storage, .retryable = true } };
    defer rows.deinit();
    for (rows.items) |row| {
        try io.checkCancel();
        out.before = row.position;
        const doc = matrix.parseJson(gpa, row.event.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer doc.deinit();
        const event = doc.value;
        if (!std.mem.eql(u8, Inbox.string(event, "sender") orelse continue, request.user_id)) continue;
        const kind = Inbox.string(event, "type") orelse continue;
        if (!std.mem.eql(u8, kind, "m.room.message") and !std.mem.eql(u8, kind, "m.room.encrypted")) continue;
        // In an encrypted event, only the relation of an edit can be read, not its new content.
        if (Inbox.field(event, "content")) |content| if (Inbox.field(content, "m.relates_to")) |relation| {
            if (std.mem.eql(u8, Inbox.string(relation, "rel_type") orelse "", "m.replace")) continue;
        };
        out.messages += 1;
        const stamp = Inbox.field(event, "origin_server_ts") orelse continue;
        if (stamp != .number_string) continue;
        const ms = std.fmt.parseInt(u64, stamp.number_string, 10) catch continue;
        out.first_ms = @min(ms, out.first_ms orelse ms);
        out.last_ms = @max(ms, out.last_ms orelse ms);
    }
    out.done = rows.items.len < count_page;
    return .{ .activity = out };
}

/// A role change that can be offered. `irreversible` if the account cannot undo it.
pub const Offer = struct {
    /// Of the role.
    level: i64,
    /// Of the member once it is done.
    result: i64,
    irreversible: bool,
};

/// `take` is null if the role cannot be taken away.
pub const Held = struct { level: i64, take: ?Offer };

pub const Member = struct {
    user_id: Text,
    membership: enum { join, invite },
    /// Creators of version 12 rooms have no level and outrank everyone.
    creator: bool = false,
    /// Null when the power levels are missing or malformed.
    level: ?i64 = null,
    kick: Decision = .denied,
    ban: Decision = .denied,
    /// By level, highest first. Empty for a member with only the default role.
    held: []const Held = &.{},
    /// The other roles, but for changes the server would refuse. By level, highest first.
    offers: []const Offer = &.{},

    /// How the role can be given or taken, if it can.
    pub fn change(self: Member, level: i64, on: bool) ?Offer {
        if (on) {
            for (self.offers) |found| if (found.level == level) return found;
        } else for (self.held) |found| if (found.level == level) return found.take;
        return null;
    }
};

pub const Ban = struct { user_id: Text, display_name: ?Text = null, unban: Decision };

/// Someone who asks to join.
pub const Knock = struct { user_id: Text, display_name: ?Text = null, reason: ?Text = null, reject: Decision };

pub const State = struct {
    room_id: Text,
    name: Text = "",
    topic: Text = "",
    address: Text = "",
    /// Always a valid `mxc://` address.
    avatar_url: ?Text = null,
    /// Null if it is unknown.
    version: ?u8 = null,
    /// The version as the room names it. Null without a readable `m.room.create`.
    version_name: ?Text = null,
    /// Null for a value that no specification has.
    history: ?History = .shared,
    guests_can_join: bool = false,
    /// Null when the power levels are missing or malformed.
    levels: ?Levels = null,
    /// By level, highest first.
    roles: []const Role = &.{},
    /// By user ID.
    powers: []const Power = &.{},
    set_roles: Decision,
    set_history: Decision,
    set_guests: Decision,
    encrypt: Decision,
    set_levels: Decision,
    upgrade: Decision,
    join_rule: ?ce.JoinRule = null,
    set_name: Decision,
    set_topic: Decision,
    set_address: Decision,
    set_avatar: Decision,
    set_packs: Decision,
    invite: Decision,
    set_join_rule: Decision,
    redact_others: Decision,
    pin: Decision,
    invited: []const Inbox.RoomMember = &.{},
    knocks: []const Knock = &.{},
    banned_count: usize = 0,
    /// Filled while `Focus.bans`.
    banned: []const Ban = &.{},
    /// The focused user, while in the room.
    member: ?Member = null,

    pub fn role(self: *const State, level: i64) ?Role {
        for (self.roles) |found| if (found.level == level) return found;
        return null;
    }

    /// Null for users of the default level.
    pub fn power(self: *const State, user_id: Text) ?Power {
        return self.powers[std.sort.binarySearch(Power, self.powers, user_id, Power.order) orelse return null];
    }
};

/// Null unless the room is joined. The result lives in `keep`, and nothing else does.
pub fn snapshot(keep: std.mem.Allocator, store: *const SyncStore, me: Text, focus: Focus) error{OutOfMemory}!?State {
    const room = store.rooms.getPtr(focus.room_id) orelse return null;
    if (room.membership != .join) return null;
    const own = UserId.parseHistorical(me) catch return null;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const check: Check = .{ .a = a, .room = room, .own = own };
    // Stands for any other user of the default level.
    const other = UserId.parseHistorical("@_:invalid") catch unreachable;
    var state: State = .{
        .room_id = try keep.dupe(u8, focus.room_id),
        .set_name = try check.can(.{ .send_state = .{ .event_type = "m.room.name" } }),
        .set_topic = try check.can(.{ .send_state = .{ .event_type = "m.room.topic" } }),
        .set_address = try check.can(.{ .send_state = .{ .event_type = "m.room.canonical_alias" } }),
        .set_avatar = try check.can(.{ .send_state = .{ .event_type = "m.room.avatar" } }),
        // The one that a new pack gets.
        .set_packs = try check.can(.{ .send_state = .{ .event_type = Inbox.Emotes.room_types[1] } }),
        .invite = try check.can(.{ .invite = other }),
        .set_join_rule = try check.can(.{ .send_state = .{ .event_type = "m.room.join_rules" } }),
        .redact_others = try check.can(.{ .redact = other }),
        .pin = try check.can(.{ .send_state = .{ .event_type = "m.room.pinned_events" } }),
        .avatar_url = try Inbox.avatarUrl(keep, room),
        .set_history = try check.can(.{ .send_state = .{ .event_type = "m.room.history_visibility" } }),
        .set_guests = try check.can(.{ .send_state = .{ .event_type = "m.room.guest_access" } }),
        .encrypt = try check.can(.{ .send_state = .{ .event_type = "m.room.encryption" } }),
        .set_levels = try check.can(.{ .send_state = .{ .event_type = "m.room.power_levels" } }),
        .upgrade = try check.can(.{ .send_state = .{ .event_type = "m.room.tombstone" } }),
        .set_roles = try check.can(.{ .send_state = .{ .event_type = role_event } }),
    };
    var default_level: i64 = 0;
    if (try stateContent(a, room, "m.room.name")) |content| state.name = try keep.dupe(u8, Inbox.string(content, "name") orelse "");
    if (try stateContent(a, room, "m.room.topic")) |content| state.topic = try keep.dupe(u8, Inbox.string(content, "topic") orelse "");
    if (try stateContent(a, room, "m.room.canonical_alias")) |content| state.address = try keep.dupe(u8, Inbox.string(content, "alias") orelse "");
    if (try decode(a, room, "m.room.create", "")) |event| if (ce.Create.parse(event)) |create| {
        switch (create.room_version) {
            .known => |number| {
                state.version = number;
                state.version_name = try std.fmt.allocPrint(keep, "{d}", .{number});
            },
            .unknown => |name| state.version_name = try keep.dupe(u8, name),
        }
        if (try decode(a, room, "m.room.power_levels", "")) |levels_event| if (ce.PowerLevels.parse(levels_event, create.room_version)) |levels| {
            var found: Levels = .{ .values = undefined, .own = if (create.room_version.hasAdditionalCreators() and create.isCreator(me)) max_level else levels.userLevel(me) };
            for (&found.values, std.enums.values(Threshold)) |*value, threshold| value.* = threshold.of(levels);
            state.levels = found;
            default_level = levels.users_default orelse 0;
            state.powers = try powersOf(keep, create, levels);
        } else |_| {};
    } else |_| {};
    if (try stateContent(a, room, "m.room.history_visibility")) |content| {
        state.history = std.meta.stringToEnum(History, Inbox.string(content, "history_visibility") orelse "");
    }
    if (try stateContent(a, room, "m.room.guest_access")) |content| {
        state.guests_can_join = std.mem.eql(u8, Inbox.string(content, "guest_access") orelse "", "can_join");
    }
    if (try decode(a, room, "m.room.join_rules", "")) |event| {
        if (ce.JoinRules.parse(event)) |rules| state.join_rule = rules.rule else |_| {}
    }

    const roles = try rolesOf(keep, a, store, focus.room_id, try stateContent(a, room, role_event), default_level, true);
    state.roles = roles;
    try fillRoles(keep, a, room, state, roles, default_level);

    var invited: std.ArrayList(Inbox.RoomMember) = .empty;
    var banned: std.ArrayList(Ban) = .empty;
    var knocks: std.ArrayList(Knock) = .empty;
    for (room.state.keys(), room.state.values()) |key, raw| {
        if (!std.mem.eql(u8, key.event_type, "m.room.member")) continue;
        const member = try parseMember(a, raw) orelse continue;
        if (member.membership == .ban) state.banned_count += 1;
        if (member.membership == .knock) try knocks.append(keep, .{
            .user_id = try keep.dupe(u8, member.user_id.bytes),
            .display_name = if (member.displayname) |text| try keep.dupe(u8, text) else null,
            .reason = if (member.reason) |text| try keep.dupe(u8, text) else null,
            .reject = try check.can(.{ .kick = member.user_id }),
        });
        if (member.membership != .invite and !(member.membership == .ban and focus.bans)) continue;
        const user_id = try keep.dupe(u8, member.user_id.bytes);
        const name: ?Text = if (member.displayname) |text| try keep.dupe(u8, text) else null;
        if (member.membership == .invite) {
            try invited.append(keep, .{ .user_id = user_id, .display_name = name });
        } else try banned.append(keep, .{ .user_id = user_id, .display_name = name, .unban = try check.can(.{ .unban = member.user_id }) });
    }
    state.invited = invited.items;
    state.banned = banned.items;
    state.knocks = knocks.items;
    if (focus.user_id) |user_id| if (try selected(keep, check, user_id, state.roles)) |found| {
        state.member = found;
        state.member.?.user_id = try keep.dupe(u8, found.user_id);
    };
    return state;
}

const ParentSpace = struct { id: Text, title: Text, canonical: bool = false };

/// Joined Spaces that contain `room_id` via validated `m.space.child` links, direct parents first
/// (canonical `m.space.parent` first, then sorted by room ID within each BFS layer), up to depth 8.
fn parentSpaces(a: std.mem.Allocator, store: *const SyncStore, room_id: Text) error{OutOfMemory}![]const ParentSpace {
    var out: std.ArrayList(ParentSpace) = .empty;
    var queue: std.ArrayList(Text) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.put(a, room_id, {});
    try queue.append(a, room_id);
    const origin_room = store.rooms.getPtr(room_id);
    var head: usize = 0;
    var depth: usize = 0;
    while (head < queue.items.len and depth < 8) : (depth += 1) {
        const level_end = queue.items.len;
        var layer: std.ArrayList(ParentSpace) = .empty;
        while (head < level_end) : (head += 1) {
            const child_id = queue.items[head];
            for (store.rooms.keys(), store.rooms.values()) |candidate_id, *candidate| {
                if (candidate.membership != .join or seen.contains(candidate_id)) continue;
                const child_ev = try decode(a, candidate, "m.space.child", child_id) orelse continue;
                const parsed_child = ce.SpaceChild.parse(child_ev) catch continue;
                if (parsed_child == null) continue;
                const create_ev = try decode(a, candidate, "m.room.create", "") orelse continue;
                const create = ce.Create.parse(create_ev) catch continue;
                if (!create.isSpace()) continue;
                try seen.put(a, candidate_id, {});
                var is_canonical = false;
                if (depth == 0) if (origin_room) |room| {
                    if (try decode(a, room, "m.space.parent", candidate_id)) |parent_ev| {
                        if (ce.SpaceParent.parse(parent_ev) catch null) |parsed_parent| {
                            is_canonical = parsed_parent.canonical;
                        }
                    }
                };
                const title = Inbox.title(a, candidate, candidate_id) catch candidate_id;
                try layer.append(a, .{ .id = candidate_id, .title = title, .canonical = is_canonical });
            }
        }
        std.mem.sort(ParentSpace, layer.items, {}, struct {
            fn before(_: void, x: ParentSpace, y: ParentSpace) bool {
                if (x.canonical != y.canonical) return x.canonical;
                return std.mem.lessThan(u8, x.id, y.id);
            }
        }.before);
        for (layer.items) |space| {
            try queue.append(a, space.id);
            try out.append(a, space);
        }
    }
    return out.items;
}

fn parseRoleIcon(tag: Value) ?RoleIcon {
    const icon_val = Inbox.field(tag, "icon") orelse return null;
    const key_str = Inbox.string(icon_val, "key") orelse return null;
    return RoleIcon.fromKey(key_str);
}

/// The levels that the room describes, optionally inherited Space roles, and the usual ones.
fn rolesOf(keep: std.mem.Allocator, a: std.mem.Allocator, store: *const SyncStore, room_id: Text, content: ?Value, default_level: i64, include_space: bool) error{OutOfMemory}![]Role {
    var out: std.ArrayList(Role) = .empty;
    if (content) |tags| if (tags == .object) for (tags.object.keys(), tags.object.values()) |key, tag| {
        if (out.items.len == max_roles) break;
        const level = parseLevel(key) orelse continue;
        if (tag != .object) continue;
        const name = std.mem.trim(u8, Inbox.string(tag, "name") orelse "", " \t\r\n");
        try out.append(keep, .{
            .level = level,
            .name = if (name.len == 0) null else try keep.dupe(u8, name),
            .color = parseColor(Inbox.string(tag, "color") orelse ""),
            .icon = parseRoleIcon(tag),
            .is_own = true,
        });
    };
    // Inherit roles from parent Spaces when the room has not overridden that level.
    if (include_space) for (try parentSpaces(a, store, room_id)) |space| {
        const space_room = store.rooms.getPtr(space.id) orelse continue;
        const space_tags = try stateContent(a, space_room, role_event) orelse continue;
        if (space_tags != .object) continue;
        for (space_tags.object.keys(), space_tags.object.values()) |key, tag| {
            const level = parseLevel(key) orelse continue;
            if (tag != .object) continue;
            const existing: ?*Role = for (out.items) |*found| {
                if (found.level == level) break found;
            } else null;
            if (existing) |found| {
                found.has_space_default = true;
                continue;
            }
            if (out.items.len == max_roles) break;
            const name = std.mem.trim(u8, Inbox.string(tag, "name") orelse "", " \t\r\n");
            try out.append(keep, .{
                .level = level,
                .name = if (name.len == 0) null else try keep.dupe(u8, name),
                .color = parseColor(Inbox.string(tag, "color") orelse ""),
                .icon = parseRoleIcon(tag),
                .is_own = false,
                .from_space = try keep.dupe(u8, space.title),
                .has_space_default = true,
            });
        }
    };
    for ([_]i64{ 100, 50, default_level }) |level| {
        for (out.items) |found| {
            if (found.level == level) break;
        } else try out.append(keep, .{ .level = level });
    }
    std.mem.sort(Role, out.items, {}, struct {
        fn higher(_: void, x: Role, y: Role) bool {
            return x.level > y.level;
        }
    }.higher);
    return out.items;
}

/// Notes in `roles` who has each of them.
fn fillRoles(keep: std.mem.Allocator, a: std.mem.Allocator, room: *const SyncStore.Room, state: State, roles: []Role, default_level: i64) error{OutOfMemory}!void {
    const lists = try a.alloc(std.ArrayList(Text), roles.len);
    @memset(lists, .empty);
    const Fill = struct {
        fn add(gpa: std.mem.Allocator, all: []const Role, out: []std.ArrayList(Text), user_id: Text, level: i64) !void {
            for (all, out) |role, *list| if (role.level == level) return list.append(gpa, user_id);
        }
    };
    for (state.powers) |power| {
        if (try hasJoined(a, room, power.user_id)) try Fill.add(keep, roles, lists, power.user_id, power.level orelse continue);
    }
    for (room.state.keys()) |key| {
        if (!std.mem.eql(u8, key.event_type, member_event)) continue;
        const user_id = try std.mem.concat(keep, u8, &.{ "@", key.state_key });
        if (!try hasJoined(a, room, user_id)) continue;
        const level = if (state.power(user_id)) |power| power.level orelse continue else default_level;
        const noted = try notedLevels(a, if (try decode(a, room, member_event, key.state_key)) |event| Inbox.field(event.raw, "content") else null);
        for (try heldLevels(a, noted, level, default_level, roles)) |held| {
            if (held != level) try Fill.add(keep, roles, lists, user_id, held);
        }
    }
    for (roles, lists) |*role, list| role.user_ids = list.items;
}

fn hasJoined(a: std.mem.Allocator, room: *const SyncStore.Room, user_id: Text) error{OutOfMemory}!bool {
    const member = try parseMember(a, room.stateEvent("m.room.member", user_id) orelse return false) orelse return false;
    return member.membership == .join;
}

/// A level written like in canonical JSON, so that two keys never mean the same one.
fn parseLevel(text: Text) ?i64 {
    const level = std.fmt.parseInt(i64, text, 10) catch return null;
    if (level > max_level or level < -max_level) return null;
    var buffer: [24]u8 = undefined;
    const written = std.fmt.bufPrint(&buffer, "{d}", .{level}) catch unreachable;
    return if (std.mem.eql(u8, written, text)) level else null;
}

/// `#rrggbb`, or null.
fn parseColor(text: Text) ?u24 {
    if (text.len != 7 or text[0] != '#') return null;
    for (text[1..]) |byte| if (!std.ascii.isHex(byte)) return null;
    return std.fmt.parseInt(u24, text[1..], 16) catch null;
}

fn powersOf(keep: std.mem.Allocator, create: ce.Create, levels: ce.PowerLevels) error{OutOfMemory}![]const Power {
    var out: std.ArrayList(Power) = .empty;
    const has_creators = create.room_version.hasAdditionalCreators();
    var users = levels.users.iterator();
    while (users.next()) |user| {
        if (user.level == levels.users_default orelse 0 or has_creators and create.isCreator(user.key)) continue;
        try out.append(keep, .{ .user_id = try keep.dupe(u8, user.key), .level = user.level });
    }
    if (has_creators) {
        if (create.sender) |sender| try out.append(keep, .{ .user_id = try keep.dupe(u8, sender.bytes), .level = null });
        var it = create.additionalCreators();
        while (it.next()) |creator| try out.append(keep, .{ .user_id = try keep.dupe(u8, creator.bytes), .level = null });
    }
    std.mem.sort(Power, out.items, {}, Power.less);
    return out.items;
}

fn selected(keep: std.mem.Allocator, check: Check, user_id: Text, roles: []const Role) !?Member {
    const a = check.a;
    const raw = check.room.stateEvent("m.room.member", user_id) orelse return null;
    const parsed = try parseMember(a, raw) orelse return null;
    var out: Member = .{
        .user_id = parsed.user_id.bytes,
        .membership = switch (parsed.membership) {
            .join => .join,
            .invite => .invite,
            else => return null,
        },
    };
    const self = std.mem.eql(u8, user_id, check.own.bytes);
    // Removing oneself is leaving the room.
    if (!self) {
        out.kick = try check.can(.{ .kick = parsed.user_id });
        out.ban = try check.can(.{ .ban = parsed.user_id });
    }

    const create = if (try decode(a, check.room, "m.room.create", "")) |event| ce.Create.parse(event) catch null else null;
    var my_creator = false;
    if (create) |found| if (found.room_version.hasAdditionalCreators()) {
        out.creator = found.isCreator(user_id);
        my_creator = found.isCreator(check.own.bytes);
    };
    if (out.creator) return out;
    const version: ce.RoomVersion = if (create) |found| found.room_version else .{ .unknown = "" };
    const levels = if (try decode(a, check.room, "m.room.power_levels", "")) |event| ce.PowerLevels.parse(event, version) catch null else null;
    if (levels) |found| out.level = found.userLevel(user_id);

    var offers: std.ArrayList(Offer) = .empty;
    const found = levels orelse {
        // Unknown: the worker reads the current levels before it changes anything.
        for (roles) |role| if (role.level != 0) try offers.append(keep, .{ .level = role.level, .result = role.level, .irreversible = self or role.level >= 100 });
        out.offers = offers.items;
        return out;
    };
    const level = out.level.?;
    const default_level = found.users_default orelse 0;
    // The rules look at the old and the new level. The old one is the same for every role.
    var content = (try stateContent(a, check.room, "m.room.power_levels")).?;
    const may_set = try withLevel(a, &content, user_id, level - 1, found) and try check.can(.{ .set_power_levels = content }) != .denied;
    const own = if (my_creator) max_level else found.userLevel(check.own.bytes);
    const may_note = try check.can(.{ .send_state = .{ .event_type = member_event, .state_key = memberKey(user_id) } }) != .denied;
    const noted = try notedLevels(a, if (try decode(a, check.room, member_event, memberKey(user_id))) |event| Inbox.field(event.raw, "content") else null);
    const now = try heldLevels(a, noted, level, default_level, roles);

    var held: std.ArrayList(Held) = .empty;
    const View = struct {
        fn offer(arena: std.mem.Allocator, plan_of: Plan.Input, change: Plan.Change, rights: struct { set: bool, note: bool, own: i64, self: bool, creator: bool }) !?Offer {
            const plan = try Plan.of(arena, plan_of, change);
            if (plan.level != plan_of.level and !(rights.set and plan.level <= rights.own)) return null;
            if (!std.mem.eql(i64, plan.noted, plan_of.noted) and !rights.note) return null;
            return .{
                .level = change.level,
                .result = plan.level,
                .irreversible = plan.level != plan_of.level and !rights.creator and if (rights.self) plan.level < plan_of.level else plan.level >= rights.own,
            };
        }
    };
    const input: Plan.Input = .{ .noted = noted, .level = level, .default_level = default_level, .roles = roles };
    for (now) |one| try held.append(keep, .{ .level = one, .take = try View.offer(a, input, .{ .level = one, .on = false }, .{ .set = may_set, .note = may_note, .own = own, .self = self, .creator = my_creator }) });
    for (roles) |role| {
        if (role.level == default_level or std.mem.findScalar(i64, now, role.level) != null) continue;
        // Inherited Space roles are presentation-only until authored on the room, so they cannot
        // be stacked as secondary noted levels below an existing higher power level.
        if (role.from_space != null and role.level < level and role.level > default_level) continue;
        if (try View.offer(a, input, .{ .level = role.level, .on = true }, .{ .set = may_set, .note = may_note, .own = own, .self = self, .creator = my_creator })) |offer| try offers.append(keep, offer);
    }
    out.held = held.items;
    out.offers = offers.items;
    return out;
}

fn memberKey(user_id: Text) Text {
    return user_id[1..];
}

/// What a `member_event` says, in its order.
fn notedLevels(a: std.mem.Allocator, content: ?Value) error{OutOfMemory}![]const i64 {
    var out: std.ArrayList(i64) = .empty;
    const list = Inbox.field(content orelse return &.{}, "levels") orelse return &.{};
    if (list != .array) return &.{};
    for (list.array.items) |item| {
        if (out.items.len == max_roles) break;
        try out.append(a, switch (item) {
            .integer => |level| level,
            .number_string => |text| parseLevel(text) orelse continue,
            else => continue,
        });
    }
    return out.items;
}

/// The roles of a member, highest first. The power level decides: what is noted above it does not count, nor
/// does a role that the room itself no longer defines, so that taking a role away never leaves a level that
/// nobody approved in this room (including levels introduced unilaterally by an external Space).
fn heldLevels(a: std.mem.Allocator, noted: []const i64, level: i64, default_level: i64, roles: []const Role) error{OutOfMemory}![]const i64 {
    var out: std.ArrayList(i64) = .empty;
    if (level != default_level) try out.append(a, level);
    for (roles) |role| {
        if (role.from_space != null) continue;
        if (role.level < level and role.level > default_level and std.mem.findScalar(i64, noted, role.level) != null) try out.append(a, role.level);
    }
    return out.items;
}

/// What giving or taking a role makes of a member: the highest role is the power level, and the others are noted.
const Plan = struct {
    level: i64,
    noted: []const i64,

    const Input = struct { noted: []const i64, level: i64, default_level: i64, roles: []const Role };
    const Change = struct { level: i64, on: bool };

    fn of(a: std.mem.Allocator, now: Input, change: Change) error{OutOfMemory}!Plan {
        var list: std.ArrayList(i64) = .empty;
        for (try heldLevels(a, now.noted, now.level, now.default_level, now.roles)) |level| {
            // A role below the default one takes rights away, so it stands alone.
            if (level == change.level or change.on and (change.level < now.default_level or level < now.default_level)) continue;
            try list.append(a, level);
        }
        if (change.on and change.level != now.default_level) try list.append(a, change.level);
        std.mem.sort(i64, list.items, {}, std.sort.desc(i64));
        if (list.items.len == 0) return .{ .level = now.default_level, .noted = &.{} };
        return .{ .level = list.items[0], .noted = list.items[1..] };
    }
};

const Check = struct {
    a: std.mem.Allocator,
    room: *const SyncStore.Room,
    own: UserId,

    fn can(self: Check, action: permissions.Action) !Decision {
        return permissions.check(self.a, self.room, self.own, self.own, action);
    }
};

/// Null when absent or malformed.
fn decode(a: std.mem.Allocator, room: *const SyncStore.Room, event_type: Text, state_key: Text) error{OutOfMemory}!?matrix.Event {
    const raw = room.stateEvent(event_type, state_key) orelse return null;
    const decoded = raw.decode(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEvent => return null,
    };
    return decoded.value;
}

fn stateContent(a: std.mem.Allocator, room: *const SyncStore.Room, event_type: Text) !?Value {
    const event = try decode(a, room, event_type, "") orelse return null;
    return Inbox.field(event.raw, "content");
}

fn parseMember(a: std.mem.Allocator, raw: anytype) !?ce.Member {
    const decoded = raw.decode(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEvent => return null,
    };
    return ce.Member.parse(decoded.value) catch null;
}

/// Sets only the entry of `user_id`, or removes it for the default level. False if `content` cannot hold it.
fn withLevel(a: std.mem.Allocator, content: *Value, user_id: Text, level: i64, levels: ce.PowerLevels) error{OutOfMemory}!bool {
    const is_default = level == levels.users_default orelse 0;
    if (content.* != .object) return false;
    if (content.object.getPtr("users") == null) {
        if (is_default) return true;
        try content.object.put(a, "users", .{ .object = .empty });
    }
    const users = content.object.getPtr("users").?;
    if (users.* != .object) return false;
    if (is_default) {
        _ = users.object.orderedRemove(user_id);
    } else try users.object.put(a, user_id, .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{level}) });
    return true;
}

const Context = struct {
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    rooms: *const SyncStore,
};

/// Runs a moderation request, or returns null if it is another kind of request.
pub fn run(
    io: std.Io,
    a: std.mem.Allocator,
    http: *matrix.HttpClient,
    session: *const matrix.auth.Session,
    rooms: *const SyncStore,
    request: Action.Request,
) !?Action.Outcome {
    const ctx: Context = .{ .io = io, .a = a, .http = http, .session = session, .rooms = rooms };
    const api = matrix.rooms;
    switch (request) {
        inline .kick_user, .ban_user, .unban_user => |r, tag| {
            if (r.reason) |reason| if (reason.len > max_reason) return invalid;
            const send = switch (tag) {
                .kick_user => api.kick,
                .ban_user => api.ban,
                else => api.unban,
            };
            return switch (try send(http, a, session, r, .{})) {
                .failed => |reason| .{ .failed = .from(reason, io) },
                else => .done,
            };
        },
        .set_role => |r| return try setRole(ctx, r.room_id, r.user_id, r.level, r.on),
        .describe_role => |r| return try describeRole(ctx, r.room_id, r.level, r.name, r.color, r.icon),
        .forget_role => |r| return try forgetRole(ctx, r.room_id, r.level),
        .set_room_name => |r| {
            if (r.name.len > max_name) return invalid;
            return try put(ctx, r.room_id, "m.room.name", try std.json.Stringify.valueAlloc(a, .{ .name = r.name }, .{}));
        },
        .remove_room_avatar => |r| return try put(ctx, r.room_id, "m.room.avatar", "{}"),
        .set_room_topic => |r| return try setTopic(ctx, r.room_id, r.topic),
        .pin_message => |r| return try pin(ctx, r.room_id, r.event_id, r.pinned),
        // An empty list would admit nobody.
        .set_join_rule => |r| return if (r.rule == .spaces and r.spaces.len == 0) invalid else try put(ctx, r.room_id, "m.room.join_rules", try accessContent(a, r.rule, r.spaces)),
        .set_history_visibility => |r| return try put(ctx, r.room_id, "m.room.history_visibility", try std.json.Stringify.valueAlloc(a, .{ .history_visibility = r.visibility }, .{})),
        .set_guest_access => |r| return try put(ctx, r.room_id, "m.room.guest_access", if (r.can_join) "{\"guest_access\":\"can_join\"}" else "{\"guest_access\":\"forbidden\"}"),
        .enable_encryption => |r| return try encrypt(ctx, r.room_id),
        .set_power_levels => |r| return try setLevels(ctx, r.room_id, r.changes),
        .set_room_address => |r| return try setAddress(ctx, r.room_id, r.address),
        else => return null,
    }
}

/// The content of `m.room.join_rules`.
pub fn accessContent(a: std.mem.Allocator, access: Access, spaces: []const Text) error{OutOfMemory}!Text {
    const rule: Text = switch (access) {
        .public => "public",
        .knock => "knock",
        .invite => "invite",
        .spaces => {
            const Allowed = struct { type: Text = "m.room_membership", room_id: Text };
            const allow = try a.alloc(Allowed, spaces.len);
            for (allow, spaces) |*entry, id| entry.* = .{ .room_id = id };
            return std.json.Stringify.valueAlloc(a, .{ .join_rule = "restricted", .allow = allow }, .{});
        },
    };
    return std.json.Stringify.valueAlloc(a, .{ .join_rule = rule }, .{});
}

/// Registers the address on the own server if it is new, then makes it the main one of the room.
fn setAddress(ctx: Context, room_id: Text, typed: Text) !Action.Outcome {
    const server = @import("Rooms.zig").serverOf(ctx.session.user_id);
    var alias: Text = "";
    if (typed.len > 0) {
        const name = typed[if (typed[0] == '#') 1 else 0..];
        alias = try if (std.mem.findScalar(u8, name, ':') == null) std.fmt.allocPrint(ctx.a, "#{s}:{s}", .{ name, server }) else std.fmt.allocPrint(ctx.a, "#{s}", .{name});
        const parsed = matrix.RoomAlias.parse(alias) catch return invalid;
        if (parsed.localpart.len == 0 or !std.mem.eql(u8, parsed.server.bytes, server)) return invalid;
        switch (try matrix.directory.createAlias(ctx.http, ctx.a, ctx.session, alias, room_id, .{})) {
            .done => {},
            .failed => |reason| {
                // It can be there already, also from a try whose answer was lost.
                const failure: Action.Failure = .from(reason, ctx.io);
                if (failure.status != 409) return .{ .failed = failure };
                switch (try matrix.directory.resolveAlias(ctx.http, ctx.a, ctx.session, alias, .{})) {
                    .resolved => |found| if (!std.mem.eql(u8, found.room_id, room_id)) return .{ .failed = .{ .kind = .address_taken } },
                    .failed => |why| {
                        const unresolved: Action.Failure = .from(why, ctx.io);
                        return .{ .failed = if (unresolved.kind == .not_found) .{ .kind = .address_taken } else unresolved };
                    },
                }
            },
        }
    }
    var content: Value = switch (try read(ctx, room_id, "m.room.canonical_alias")) {
        .content => |value| value,
        .missing => .{ .object = .empty },
        .failed => |failure| return .{ .failed = failure },
    };
    if (content != .object) return .{ .failed = .{ .kind = .invalid_response } };
    if (alias.len > 0) try content.object.put(ctx.a, "alias", .{ .string = alias }) else _ = content.object.orderedRemove("alias");
    return put(ctx, room_id, "m.room.canonical_alias", try std.json.Stringify.valueAlloc(ctx.a, content, .{}));
}

const invalid: Action.Outcome = .{ .failed = .{ .kind = .invalid_request } };

fn put(ctx: Context, room_id: Text, event_type: Text, content: Text) !Action.Outcome {
    return putKeyed(ctx, room_id, event_type, "", content);
}

fn putKeyed(ctx: Context, room_id: Text, event_type: Text, state_key: Text, content: Text) !Action.Outcome {
    return switch (try matrix.rooms.putState(ctx.http, ctx.a, ctx.session, .{ .room_id = room_id, .event_type = event_type, .state_key = state_key, .content = content }, .{})) {
        .sent => .done,
        .failed => |reason| .{ .failed = .from(reason, ctx.io) },
    };
}

const Current = union(enum) { content: Value, missing, failed: Action.Failure };

/// The content the server holds now. Numbers keep their text, so writing it back changes nothing.
fn read(ctx: Context, room_id: Text, event_type: Text) !Current {
    return readKeyed(ctx, room_id, event_type, "");
}

fn readKeyed(ctx: Context, room_id: Text, event_type: Text, state_key: Text) !Current {
    switch (try matrix.rooms.getState(ctx.http, ctx.a, ctx.session, .{ .room_id = room_id, .event_type = event_type, .state_key = state_key }, .{})) {
        .content => |bytes| {
            const value = std.json.parseFromSliceLeaky(Value, ctx.a, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failed = .{ .kind = .invalid_response } },
            };
            return .{ .content = value };
        },
        .failed => |reason| {
            const failure: Action.Failure = .from(reason, ctx.io);
            return if (failure.kind == .not_found) .missing else .{ .failed = failure };
        },
    }
}

/// A Space has no messages to encrypt. Settings that another client chose since the last sync stay.
fn encrypt(ctx: Context, room_id: Text) !Action.Outcome {
    const room = ctx.rooms.rooms.getPtr(room_id) orelse return .{ .failed = .{ .kind = .forbidden } };
    // The type of a room never changes, so the synced one is enough. Without it nothing is certain.
    const event = try decode(ctx.a, room, "m.room.create", "") orelse return invalid;
    const create = ce.Create.parse(event) catch return invalid;
    if (create.isSpace()) return invalid;
    switch (try read(ctx, room_id, "m.room.encryption")) {
        .content => return .done,
        .missing => {},
        .failed => |failure| return .{ .failed = failure },
    }
    return put(ctx, room_id, "m.room.encryption", "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}");
}

const CurrentLevels = union(enum) {
    /// `content` is what the server has, and `levels` borrows it.
    found: struct { room: *const SyncStore.Room, content: Value, levels: ce.PowerLevels, own: i64 },
    failed: Action.Failure,
};

/// Reads the levels right before a change. Never builds them from defaults, which would hand out or take
/// away rights.
fn readLevels(ctx: Context, room_id: Text) !CurrentLevels {
    const unusable: CurrentLevels = .{ .failed = .{ .kind = .unusable_power_levels } };
    const content = switch (try read(ctx, room_id, "m.room.power_levels")) {
        .content => |value| value,
        .missing => return unusable,
        .failed => |failure| return if (failure.kind == .invalid_response) unusable else .{ .failed = failure },
    };
    const room = ctx.rooms.rooms.getPtr(room_id) orelse return .{ .failed = .{ .kind = .forbidden } };
    const create = if (try decode(ctx.a, room, "m.room.create", "")) |event| ce.Create.parse(event) catch null else null;
    const version: ce.RoomVersion = if (create) |found| found.room_version else .{ .unknown = "" };
    var raw: std.json.ObjectMap = .empty;
    try raw.put(ctx.a, "type", .{ .string = "m.room.power_levels" });
    try raw.put(ctx.a, "state_key", .{ .string = "" });
    try raw.put(ctx.a, "content", content);
    const event = matrix.Event.fromValue(.{ .object = raw }) catch return unusable;
    const levels = ce.PowerLevels.parse(event, version) catch return unusable;
    const me = ctx.session.user_id;
    const is_creator = version.hasAdditionalCreators() and create.?.isCreator(me);
    return .{ .found = .{ .room = room, .content = content, .levels = levels, .own = if (is_creator) max_level else levels.userLevel(me) } };
}

fn putLevels(ctx: Context, room_id: Text, room: *const SyncStore.Room, content: Value) !Action.Outcome {
    const own = UserId.parseHistorical(ctx.session.user_id) catch return invalid;
    if (try permissions.check(ctx.a, room, own, own, .{ .set_power_levels = content }) == .denied) return .{ .failed = .{ .kind = .forbidden } };
    return put(ctx, room_id, "m.room.power_levels", try std.json.Stringify.valueAlloc(ctx.a, content, .{}));
}

/// Alters only the levels that are new, inside the content that the server has.
fn setLevels(ctx: Context, room_id: Text, changes: []const LevelChange) !Action.Outcome {
    for (changes) |change| if (change.level > max_level or change.level < -max_level) return invalid;
    var current = switch (try readLevels(ctx, room_id)) {
        .found => |found| found,
        .failed => |failure| return .{ .failed = failure },
    };
    var is_new = false;
    for (changes) |change| {
        const old = change.threshold.of(current.levels);
        if (old == change.level) continue;
        // The rules of older rooms do not check all of them.
        if (old > current.own or change.level > current.own) return .{ .failed = .{ .kind = .forbidden } };
        is_new = true;
        const level: Value = .{ .number_string = try std.fmt.allocPrint(ctx.a, "{d}", .{change.level}) };
        if (change.threshold.eventType()) |event_type| {
            const entry = try current.content.object.getOrPutValue(ctx.a, "events", .{ .object = .empty });
            if (entry.value_ptr.* != .object) return .{ .failed = .{ .kind = .unusable_power_levels } };
            try entry.value_ptr.object.put(ctx.a, event_type, level);
            if (change.threshold == .call_member) {
                for ([_]Text{ "m.call.member", "m.rtc.member" }) |alias| {
                    if ((current.levels.events.get(alias) orelse current.own) <= current.own) {
                        try entry.value_ptr.object.put(ctx.a, alias, level);
                    }
                }
            }
            continue;
        }
        if (change.threshold != .notify_room) {
            try current.content.object.put(ctx.a, @tagName(change.threshold), level);
            continue;
        }
        const entry = try current.content.object.getOrPutValue(ctx.a, "notifications", .{ .object = .empty });
        if (entry.value_ptr.* != .object) return .{ .failed = .{ .kind = .unusable_power_levels } };
        try entry.value_ptr.object.put(ctx.a, "room", level);
    }
    if (!is_new) return .done;
    return putLevels(ctx, room_id, current.room, current.content);
}

/// Gives the user a role or takes it away. Alters only what is about them.
fn setRole(ctx: Context, room_id: Text, user_id: Text, role: i64, on: bool) !Action.Outcome {
    if (role > max_level or role < -max_level or user_id.len < 2) return invalid;
    var current = switch (try readLevels(ctx, room_id)) {
        .found => |found| found,
        .failed => |failure| return .{ .failed = failure },
    };
    const noted = try notedLevels(ctx.a, switch (try readKeyed(ctx, room_id, member_event, memberKey(user_id))) {
        .content => |value| value,
        .missing => null,
        .failed => |failure| return .{ .failed = failure },
    });
    const level = current.levels.userLevel(user_id);
    const default_level = current.levels.users_default orelse 0;
    // Only room-authored roles participate in permission-changing plans; inherited Space tags
    // must never revive deleted secondary roles during demotion.
    const roles = try rolesOf(ctx.a, ctx.a, ctx.rooms, room_id, try stateContent(ctx.a, current.room, role_event), default_level, false);
    // A retry after a lost answer finds the change already made.
    const plan: Plan = try .of(ctx.a, .{ .noted = noted, .level = level, .default_level = default_level, .roles = roles }, .{ .level = role, .on = on });
    // Rights are given last and taken first, so that half a change never leaves more of them than asked.
    if (plan.level < level) {
        const outcome = try setLevel(ctx, room_id, &current.content, current, user_id, plan.level);
        if (outcome != .done) return outcome;
    }
    if (!std.mem.eql(i64, plan.noted, noted)) {
        const outcome = try putKeyed(ctx, room_id, member_event, memberKey(user_id), try std.json.Stringify.valueAlloc(ctx.a, .{ .levels = plan.noted }, .{}));
        if (outcome != .done) return outcome;
    }
    return if (plan.level > level) setLevel(ctx, room_id, &current.content, current, user_id, plan.level) else .done;
}

fn setLevel(ctx: Context, room_id: Text, content: *Value, current: anytype, user_id: Text, level: i64) !Action.Outcome {
    if (!try withLevel(ctx.a, content, user_id, level, current.levels)) return .{ .failed = .{ .kind = .unusable_power_levels } };
    return putLevels(ctx, room_id, current.room, content.*);
}

/// Reads the roles right before the change, so that others stay, and so does what Zatrix does not know of this one.
fn describeRole(ctx: Context, room_id: Text, level: i64, name: Text, color: ?u24, icon: ?RoleIcon) !Action.Outcome {
    if (name.len == 0 or name.len > max_role_name or level > max_level or level < -max_level) return invalid;
    var content: Value = switch (try read(ctx, room_id, role_event)) {
        .content => |value| value,
        .missing => .{ .object = .empty },
        .failed => |failure| return .{ .failed = failure },
    };
    if (content != .object) return .{ .failed = .{ .kind = .invalid_response } };
    const entry = try content.object.getOrPutValue(ctx.a, try std.fmt.allocPrint(ctx.a, "{d}", .{level}), .{ .object = .empty });
    if (entry.value_ptr.* != .object) entry.value_ptr.* = .{ .object = .empty };
    const tag = &entry.value_ptr.object;
    try tag.put(ctx.a, "name", .{ .string = name });
    if (color) |rgb| {
        try tag.put(ctx.a, "color", .{ .string = try std.fmt.allocPrint(ctx.a, "#{x:0>6}", .{rgb}) });
    } else _ = tag.orderedRemove("color");
    if (icon) |chosen| {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(ctx.a, "key", .{ .string = chosen.key() });
        try tag.put(ctx.a, "icon", .{ .object = obj });
    } else if (tag.get("icon")) |old_icon| {
        // Keep icons from other clients (e.g. Cinny) unless it was a Zatrix built-in icon.
        if (Inbox.string(old_icon, "key")) |old_key| {
            if (RoleIcon.isOwnKey(old_key)) _ = tag.orderedRemove("icon");
        }
    }
    return put(ctx, room_id, role_event, try std.json.Stringify.valueAlloc(ctx.a, content, .{}));
}

/// Takes the name of a level. Who has the level keeps it.
fn forgetRole(ctx: Context, room_id: Text, level: i64) !Action.Outcome {
    var content: Value = switch (try read(ctx, room_id, role_event)) {
        .content => |value| value,
        .missing => return .done,
        .failed => |failure| return .{ .failed = failure },
    };
    if (content != .object) return .{ .failed = .{ .kind = .invalid_response } };
    if (!content.object.orderedRemove(try std.fmt.allocPrint(ctx.a, "{d}", .{level}))) return .done;
    return put(ctx, room_id, role_event, try std.json.Stringify.valueAlloc(ctx.a, content, .{}));
}

/// Reads the list right before the change, so that pins of others since the last sync stay.
fn pin(ctx: Context, room_id: Text, event_id: Text, pinned: bool) !Action.Outcome {
    var content: Value = switch (try read(ctx, room_id, "m.room.pinned_events")) {
        .content => |value| value,
        .missing => .{ .object = .empty },
        .failed => |failure| return .{ .failed = failure },
    };
    if (content != .object) return .{ .failed = .{ .kind = .invalid_response } };
    var list: std.json.Array = .init(ctx.a);
    var found = false;
    if (content.object.get("pinned")) |old| if (old == .array) for (old.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, event_id)) {
            found = true;
            if (!pinned) continue;
        }
        try list.append(item);
    };
    if (found == pinned) return .done;
    if (pinned) try list.append(.{ .string = event_id });
    try content.object.put(ctx.a, "pinned", .{ .array = list });
    return put(ctx, room_id, "m.room.pinned_events", try std.json.Stringify.valueAlloc(ctx.a, content, .{}));
}

/// Keeps unknown fields, and replaces the rich form (`m.topic`, Matrix 1.15) with the new text,
/// because clients prefer it over `topic`.
fn setTopic(ctx: Context, room_id: Text, topic: Text) !Action.Outcome {
    if (topic.len > max_topic) return invalid;
    var content: Value = switch (try read(ctx, room_id, "m.room.topic")) {
        .content => |value| value,
        .missing => .{ .object = .empty },
        .failed => |failure| return .{ .failed = failure },
    };
    if (content != .object) return .{ .failed = .{ .kind = .invalid_response } };
    try content.object.put(ctx.a, "topic", .{ .string = topic });
    if (content.object.getPtr("m.topic")) |rich| {
        if (topic.len == 0 or rich.* != .object) {
            _ = content.object.orderedRemove("m.topic");
        } else {
            var block: std.json.ObjectMap = .empty;
            try block.put(ctx.a, "body", .{ .string = topic });
            var list: std.json.Array = .init(ctx.a);
            try list.append(.{ .object = block });
            try rich.object.put(ctx.a, "m.text", .{ .array = list });
        }
    }
    return put(ctx, room_id, "m.room.topic", try std.json.Stringify.valueAlloc(ctx.a, content, .{}));
}
