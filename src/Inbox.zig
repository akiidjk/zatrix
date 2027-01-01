const std = @import("std");
const matrix = @import("matrix");
const Markdown = @import("client/Markdown.zig");
const Store = @import("matrix_sqlite").Store;
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
pub const Action = @import("client/Action.zig");
pub const Crypto = @import("client/Crypto.zig");
pub const Media = @import("client/Media.zig");
pub const RoomActions = @import("client/Rooms.zig");
pub const Notices = @import("client/Notices.zig");
pub const PushRules = @import("client/PushRules.zig");
pub const Moderation = @import("client/Moderation.zig");
const Search = @import("client/Search.zig");
pub const SlidingSync = @import("client/SlidingSync.zig");
pub const Devices = @import("client/Devices.zig");
pub const Account = @import("client/Account.zig");
pub const Presence = @import("client/Presence.zig");
const Direct = @import("client/Direct.zig");
pub const Ignored = @import("client/Ignored.zig");
pub const Locations = @import("client/Locations.zig");
pub const Polls = @import("client/Polls.zig");
pub const Spoilers = @import("client/Spoilers.zig");
pub const RichText = @import("client/RichText.zig");
pub const Emotes = @import("client/Emotes.zig");
pub const PackChange = @import("client/PackChange.zig");
pub const RecentEmoji = @import("client/RecentEmoji.zig");
pub const ElementSections = @import("client/ElementSections.zig");
pub const Receipts = @import("client/Receipts.zig");
pub const EventSource = @import("client/EventSource.zig");
pub const CallSignaling = @import("client/CallSignaling.zig");
pub const CallHistory = @import("client/CallHistory.zig");
const Rtc = @import("calls/RtcIntegration.zig");
const player_view = @import("ui/MediaPlayer.zig");
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Wake = @import("calls/MediaEngine.zig").Wake;
const Session = matrix.auth.Session;

pub const ms_per_day: u64 = 86_400_000;
pub const group_window_ms: u64 = 300_000;

pub const RoomMember = struct {
    user_id: Text,
    display_name: ?Text = null,
};

/// The display name of a user, or null without one.
pub fn nameOf(members: []const RoomMember, user_id: Text) ?Text {
    for (members) |member| if (std.mem.eql(u8, member.user_id, user_id)) {
        const name = std.mem.trim(u8, member.display_name orelse return null, " \t\r\n");
        return if (name.len > 0) name else null;
    };
    return null;
}

pub const Delivery = enum { synced, pending, queued_offline, sent, failed };
pub const Room = struct {
    id: Text,
    title: Text,
    /// What the room says its addresses are. Only for finding it: the server may know better.
    aliases: []const Text = &.{},
    topic: Text = "",
    encrypted: bool = false,
    notification_count: u64 = 0,
    highlight_count: u64 = 0,
    joined_member_count: u64 = 0,
    /// The other user, if the account lists the room as a direct chat.
    direct_user: ?Text = null,
    /// That user left, or was removed.
    direct_left: bool = false,
    /// Null until the push rules of the account are synced.
    notify_mode: ?PushRules.Mode = null,
    members: []const RoomMember = &.{},
    pinned_event_ids: []const Text = &.{},
    /// The newest event, which a read marker names.
    last_event_id: ?Text = null,
    /// Users who may delete the messages of others, and so end their polls.
    moderators: []const Text = &.{},
    /// The picture of each member that has one, as the member wrote it.
    avatars: std.StringHashMapUnmanaged(Text) = .empty,
    favourite: bool = false,
    /// Its place among the favourites, from 0 to 1. One without comes last.
    favourite_order: ?f64 = null,
    low_priority: bool = false,
    /// The tags that the user made, by their full names like `u.work`, sorted. Those of Element are only
    /// there if the account data names them.
    tags: []const Text = &.{},
    /// Its picture. Always a valid `mxc://` address.
    avatar_url: ?Text = null,
    /// The user marked it as unread, whatever the server counts.
    marked_unread: bool = false,
    /// Another room took its place.
    tombstone: ?Tombstone = null,
    /// The room that this one replaced. Always a valid ID.
    predecessor: ?Text = null,
    /// It is there for its call.
    is_call: bool = false,
    /// Its custom emojis and stickers.
    packs: []const Emotes.Pack = &.{},
    /// The last live share of each member who had one.
    shares: []const Locations.Share = &.{},
    /// Who is in the call. Null for a room that is there for something else while nobody is.
    rtc: ?Rtc.RtcSummary = null,
    /// What a call in it needs. Null as long as the room is not known well enough.
    call: ?Rtc.CallState = null,

    fn callSummary(self: Room, summary: Rtc.RtcSummary) ?Rtc.RtcSummary {
        return if (self.is_call or (summary.participant_count orelse 0) > 0) summary else null;
    }

    /// Whom a direct call would reach: the other one of a room of two, whether or not it is listed as a
    /// direct chat. Null if there is not exactly one.
    pub fn callPartner(self: Room, me: Text) ?Text {
        if (self.direct_user) |user| if (!self.direct_left and self.joined_member_count <= 2) return user;
        if (self.joined_member_count != 2 or self.members.len != 2) return null;
        return for (self.members) |member| {
            if (!std.mem.eql(u8, member.user_id, me)) break member.user_id;
        } else null;
    }

    pub fn isUnread(self: Room) bool {
        return self.notification_count > 0 or self.highlight_count > 0 or self.marked_unread;
    }
};
/// What `m.room.tombstone` says.
pub const Tombstone = struct {
    body: Text = "",
    /// Always a valid ID.
    replacement: ?Text = null,
    /// The server of whoever replaced it, through which the new room can be joined.
    server: ?Text = null,
};
/// A room that invited the user. Built from stripped state, so every field is unproven text of a stranger.
pub const Invite = struct {
    room_id: Text,
    title: Text,
    /// Sender of the invitation, or null if the server sent no member event for it.
    inviter: ?Text = null,
    /// How the inviter is called in the room, and their picture.
    inviter_name: ?Text = null,
    inviter_avatar: ?Text = null,
    is_direct: bool = false,
    encrypted: bool = false,
    is_space: bool = false,
    /// Null if the server did not say.
    is_public: ?bool = null,
    /// 0 if unknown.
    member_count: u64 = 0,
    topic: Text = "",
    avatar_url: ?Text = null,
};
/// A room or space that a space lists itself.
pub const SpaceChild = struct {
    id: Text,
    /// Its place in the space, valid as the specification says. One without comes last.
    order: ?Text = null,
    suggested: bool = false,
};
/// A joined space.
pub const Space = struct {
    id: Text,
    title: Text,
    /// Every room and space reachable below it, joined or not, down to `max_space_depth`.
    reachable: []const Text = &.{},
    /// Not below another joined space. Of spaces that list each other, one is top level.
    top_level: bool = true,
    /// Its picture. Always a valid `mxc://` address.
    avatar_url: ?Text = null,
    /// Its members and counts, which it has like any room.
    room: Room = .{ .id = "", .title = "" },
    /// The ones that it lists itself.
    children: []const SpaceChild = &.{},
    favourite: bool = false,
    /// As in `Room`.
    favourite_order: ?f64 = null,
    /// The account may list rooms in it, as far as the synced state tells.
    can_add: bool = false,

    pub fn lists(self: Space, room_id: Text) bool {
        return self.child(room_id) != null;
    }

    pub fn child(self: Space, room_id: Text) ?SpaceChild {
        for (self.children) |item| if (std.mem.eql(u8, item.id, room_id)) return item;
        return null;
    }

    /// The favourites come first, in the order that the user gave them.
    pub fn isBefore(_: void, x: Space, y: Space) bool {
        if (x.favourite != y.favourite) return x.favourite;
        if (x.favourite) {
            const no_order = std.math.inf(f64);
            const at = x.favourite_order orelse no_order;
            const other = y.favourite_order orelse no_order;
            if (at != other) return at < other;
        }
        return switch (std.ascii.orderIgnoreCase(x.title, y.title)) {
            .eq => std.mem.lessThan(u8, x.id, y.id),
            else => |order| order == .lt,
        };
    }

    // ponytail: linear, so filtering is rooms x reachable per frame. A set if large Spaces lag.
    pub fn contains(self: Space, room_id: Text) bool {
        for (self.reachable) |id| if (std.mem.eql(u8, id, room_id)) return true;
        return false;
    }

    /// Whether `target_id` is reachable from `root_id` across direct joined `children` links of
    /// `spaces`, without `max_space_depth` cutoff and guarding against cycles. Fails closed on OOM.
    pub fn reachesSpace(spaces: []const Space, root_id: Text, target_id: Text) bool {
        if (std.mem.eql(u8, root_id, target_id)) return true;
        const visited = gpa.alloc(bool, spaces.len) catch return true;
        defer gpa.free(visited);
        @memset(visited, false);
        const stack = gpa.alloc(usize, spaces.len) catch return true;
        defer gpa.free(stack);
        var sp: usize = 0;
        for (spaces, 0..) |s, i| if (std.mem.eql(u8, s.id, root_id)) {
            visited[i] = true;
            stack[sp] = i;
            sp += 1;
            break;
        };
        while (sp > 0) {
            sp -= 1;
            const current = spaces[stack[sp]];
            if (current.lists(target_id)) return true;
            for (spaces, 0..) |other, i| {
                if (visited[i] or !current.lists(other.id)) continue;
                visited[i] = true;
                stack[sp] = i;
                sp += 1;
            }
        }
        return false;
    }
};
pub const SpaceChildren = @import("client/SpaceChildren.zig");
pub const serverOf = RoomActions.serverOf;
pub const max_space_depth = 8;
pub const Reaction = struct {
    key: Text,
    count: usize,
    reacted_by_me: bool = false,
    /// The own reaction, to redact it.
    own_event_id: ?Text = null,
};

pub const ReplyPreview = struct {
    event_id: Text,
    sender: ?Text = null,
    body: ?Text = null,
    redacted: bool = false,
};

pub const Message = struct {
    sender: Text,
    body: Text,
    time: Text,
    timestamp_ms: ?u64 = null,
    position: ?i64 = null,
    delivery: Delivery = .synced,
    event_id: ?Text = null,
    transaction_id: ?Text = null,
    /// The event was sent encrypted.
    encrypted: bool = false,
    /// `body` and `media` hold decrypted content. Otherwise an encrypted message has a placeholder body.
    decrypted: bool = false,
    decrypt_error: ?Crypto.DecryptError = null,
    /// Same as `trust_state == .verified`.
    verified: bool = false,
    trust_state: Crypto.Trust = .none,
    /// Set for images, files, audio and video. Pass its source to `Action.Request.fetch_media`.
    media: ?matrix.media_events.MediaContent = null,
    /// `media` is a sticker, and `body` says what it shows.
    sticker: bool = false,
    /// Of a voice message.
    waveform: ?player_view.Waveform = null,
    /// Reconciled M9 relationship metadata.
    edited: bool = false,
    redacted: bool = false,
    reactions: []const Reaction = &.{},
    reply_to: ?ReplyPreview = null,
    thread_root_id: ?Text = null,
    thread_reply_count: usize = 0,
    /// Set for a readable `m.room.message`.
    msgtype: ?Text = null,
    /// Its author wanted no formatting, so Markdown in the body stays as written.
    literal: bool = false,
    /// It is the name of a thread that `sender` began with it.
    starts_thread: bool = false,
    /// `m.mentions` of the displayed content, which an edit has to keep.
    mentions: []const Text = &.{},
    mentions_room: bool = false,
    /// Relates to another event by a `rel_type`, so it cannot start a thread.
    has_rel_type: bool = false,
    /// The parts of a text that hides some of them. Then only `preview` may show in place of `body`.
    segments: []const Spoilers.Segment = &.{},
    /// Set for a text with formulas or custom emojis, which shows them instead of its body.
    rich: []const Markdown.Block = &.{},
    /// Set for a poll, whose `body` is the question.
    poll: ?Polls.Poll = null,
    /// Set for a place, which `body` has in words.
    location: ?Locations.Location = null,
    /// The events after it that show no message of their own, for the receipts that name them.
    covers: []const Text = &.{},
    /// It is no message: `sender` pinned one here.
    pin: ?Pin = null,
    /// It is no message: `sender` called here. `body` says how that went.
    call: ?CallHistory.Card = null,

    /// A message that the server has, not one on its way or a line about pins or a call.
    pub fn isStored(self: Message) bool {
        return self.delivery == .synced and self.event_id != null and self.pin == null and self.call == null;
    }

    /// How the HTML of a thread's name starts. Matrix has no names for threads, and other apps show it as
    /// a bold text.
    const thread_mark = "<strong data-zatrix-thread>";

    /// The HTML for a text that names a new thread.
    pub fn threadHtml(a: std.mem.Allocator, name: Text) error{OutOfMemory}!Text {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, thread_mark);
        for (name) |byte| switch (byte) {
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '&' => try out.appendSlice(a, "&amp;"),
            '"' => try out.appendSlice(a, "&quot;"),
            else => try out.append(a, byte),
        };
        try out.appendSlice(a, "</strong>");
        return out.items;
    }

    /// Takes over what the HTML adds to the body.
    pub fn setHtml(self: *Message, a: std.mem.Allocator, html: Text) error{OutOfMemory}!void {
        // Only with nothing else in it, or it would hide that.
        const is_text = self.media == null and std.mem.eql(u8, self.msgtype orelse "m.text", "m.text");
        if (is_text and std.mem.startsWith(u8, html, thread_mark) and std.mem.eql(u8, html, try threadHtml(a, self.body))) {
            self.starts_thread = true;
            self.literal = true;
            return;
        }
        self.literal = Markdown.isLiteral(html);
        self.segments = try Spoilers.parse(a, html);
        // Shown as they are, spoilers would hide nothing.
        self.rich = if (self.segments.len > 0) &.{} else try RichText.parse(a, html, self.body);
    }

    /// The text without what it hides, in the memory of `a`.
    pub fn preview(self: Message, a: std.mem.Allocator) Text {
        if (self.segments.len == 0) return self.body;
        return Spoilers.masked(a, self.segments) catch "[Spoiler]";
    }

    pub const Pin = struct {
        /// The pinned message, if the event tells which one is new.
        event_id: ?Text = null,
    };
};

pub fn utcDay(timestamp_ms: u64) u64 {
    return timestamp_ms / ms_per_day;
}

/// Formats a UTC day count since 1970-01-01 as `YYYY-MM-DD UTC` without external dependencies.
pub fn formatUtcDate(day: u64, buf: *[14]u8) Text {
    const safe_day = @min(day, 2_932_896); // 9999-12-31
    const z = safe_day + 719_468;
    const era = z / 146_097;
    const doe = z - era * 146_097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const year = if (m <= 2) y + 1 else y;
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} UTC", .{ year, m, d }) catch unreachable;
}

fn Snapshot(comptime T: type) type {
    return struct {
        // Wiped when freed: messages can hold decrypted text and media keys.
        arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
        items: []const T = &.{},
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = .{};
        }
    };
}
/// A part of the snapshots that several of them share. It never changes. The worker and the UI thread each
/// hold it as often as they use it, and whoever lets go last frees it.
const Piece = struct {
    holders: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
    /// What this one points into.
    base: ?*Piece = null,
    value: union(enum) {
        none,
        members: Members,
        room: struct { room: Room, is_space: bool },
        /// Points into the pieces of these Spaces, which every snapshot with it holds too.
        spaces: []const Space,
    } = .none,

    const Members = struct { list: []const RoomMember, avatars: std.StringHashMapUnmanaged(Text) };

    fn create() error{OutOfMemory}!*Piece {
        const self = try gpa.create(Piece);
        self.* = .{};
        return self;
    }

    fn hold(self: *Piece) *Piece {
        _ = self.holders.fetchAdd(1, .monotonic);
        return self;
    }

    fn release(self: *Piece) void {
        if (self.holders.fetchSub(1, .acq_rel) != 1) return;
        if (self.base) |base| base.release();
        self.arena.deinit();
        gpa.destroy(self);
    }
};

/// The pieces that are still true for the store of the client. A missing one is read again.
const Pieces = struct {
    /// By the index in the store, which never drops a room.
    rooms: std.ArrayList(Known) = .empty,
    spaces: ?*Piece = null,

    const Known = struct { members: ?*Piece = null, room: ?*Piece = null };

    /// Call this for every batch that the store applied, before the next snapshot.
    pub fn forget(self: *Pieces, store: *const matrix.SyncStore, changes: matrix.SyncStore.Changes) void {
        for (changes.account_data) |write| {
            // What `buildRoom` reads of it. The rest is read for each snapshot.
            if (!std.mem.eql(u8, write.key.event_type, "m.push_rules") and !std.mem.eql(u8, write.key.event_type, "m.direct") and !std.mem.eql(u8, write.key.event_type, ElementSections.event_type)) continue;
            for (self.rooms.items) |*known| self.dropRoom(known);
        }
        for (changes.rooms) |change| {
            const index = store.rooms.getIndex(change.room_id) orelse continue;
            if (index >= self.rooms.items.len) continue;
            const known = &self.rooms.items[index];
            self.dropRoom(known);
            const same_members = !change.resets_state and for (change.state) |write| {
                if (std.mem.eql(u8, write.key.event_type, "m.room.member")) break false;
            } else true;
            if (!same_members) drop(&known.members);
        }
    }

    fn dropRoom(self: *Pieces, known: *Known) void {
        const piece = known.room orelse return;
        // The tree of a Space depends on no other room than Spaces.
        if (piece.value.room.is_space) drop(&self.spaces);
        drop(&known.room);
    }

    fn drop(slot: *?*Piece) void {
        if (slot.*) |piece| piece.release();
        slot.* = null;
    }

    pub fn deinit(self: *Pieces) void {
        drop(&self.spaces);
        for (self.rooms.items) |*known| {
            drop(&known.room);
            drop(&known.members);
        }
        self.rooms.deinit(gpa);
        self.* = .{};
    }
};

/// Joined rooms and invites of one sync position.
const Rooms = struct {
    arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
    /// Hold what `items` and `spaces` point into. The list is in `arena`.
    pieces: std.ArrayList(*Piece) = .empty,
    items: []const Room = &.{},
    invites: []const Invite = &.{},
    spaces: []const Space = &.{},
    /// Users whose messages and invites are hidden, sorted.
    ignored: []const Text = &.{},
    /// Custom emojis and stickers for every room.
    packs: []const Emotes.Pack = &.{},
    /// Those that the user used most come first.
    recent_emoji: []const RecentEmoji.Used = &.{},
    /// The sections that Element has too, in their order.
    sections: []const ElementSections.Section = &.{},
    moderation: ?Moderation.State = null,
    /// Action ID of the `focus_moderation` that produced `moderation`.
    moderation_focus_id: u64 = 0,

    pub fn deinit(self: *Rooms) void {
        for (self.pieces.items) |piece| piece.release();
        self.arena.deinit();
        self.* = .{};
    }
};
const Messages = Snapshot(Message);
const Verifications = Snapshot(Crypto.Verification);

pub fn field(value: std.json.Value, key: Text) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

pub fn string(value: std.json.Value, key: Text) ?Text {
    const v = field(value, key) orelse return null;
    return if (v == .string and v.string.len != 0) v.string else null;
}

pub fn title(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, id: Text) !Text {
    if (try givenTitle(a, room)) |given| return given;
    return if (room.heroes.len > 0) (try directPeer(a, room, room.heroes[0])).name.? else id;
}

const Peer = struct { name: ?Text = null, left: bool = false };

/// The other user of a direct chat, who names it as long as nobody else did.
fn directPeer(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, user_id: Text) !Peer {
    const doc = try stateDoc(room, "m.room.member", user_id) orelse return .{ .name = try a.dupe(u8, localpart(user_id)) };
    defer doc.deinit();
    const content = field(doc.value, "content") orelse return .{ .name = try a.dupe(u8, localpart(user_id)) };
    const membership = string(content, "membership") orelse "";
    const name = std.mem.trim(u8, string(content, "displayname") orelse "", " \t\r\n");
    return .{
        .name = try a.dupe(u8, if (name.len > 0) name else localpart(user_id)),
        .left = std.mem.eql(u8, membership, "leave") or std.mem.eql(u8, membership, "ban"),
    };
}

/// The name or main address of the room.
fn givenTitle(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) !?Text {
    for ([_]Text{ "m.room.name", "m.room.canonical_alias" }, [_]Text{ "name", "alias" }) |kind, key| {
        const raw = room.stateEvent(kind, "") orelse continue;
        var doc = matrix.parseJson(gpa, raw.bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer doc.deinit();
        const content = field(doc.value, "content") orelse continue;
        if (string(content, key)) |name| return try a.dupe(u8, name);
    }
    return null;
}

fn invite(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, id: Text, user_id: Text) !Invite {
    var result: Invite = .{ .room_id = id, .title = "", .encrypted = Crypto.isEncrypted(room) };
    if (try stateDoc(room, "m.room.member", user_id)) |doc| {
        defer doc.deinit();
        if (string(doc.value, "sender")) |sender| result.inviter = try a.dupe(u8, sender);
        if (field(doc.value, "content")) |content| {
            const direct = field(content, "is_direct") orelse std.json.Value.null;
            result.is_direct = direct == .bool and direct.bool;
        }
    }
    if (result.inviter) |inviter| if (try stateDoc(room, "m.room.member", inviter)) |doc| {
        defer doc.deinit();
        if (field(doc.value, "content")) |content| {
            if (string(content, "displayname")) |name| result.inviter_name = try a.dupe(u8, name);
            if (string(content, "avatar_url")) |url| if (matrix.MxcUri.parse(url)) |uri| {
                result.inviter_avatar = try a.dupe(u8, uri.bytes);
            } else |_| {};
        }
    };
    if (try stateDoc(room, "m.room.join_rules", "")) |doc| {
        defer doc.deinit();
        if (string(field(doc.value, "content") orelse .null, "join_rule")) |rule| result.is_public = std.mem.eql(u8, rule, "public");
    }
    result.is_space = try isSpace(room);
    result.member_count = room.joined_member_count;
    result.topic = try topicOf(a, room);
    result.avatar_url = try avatarUrl(a, room);
    // Never fall back to a raw `!room_id` on invites: unnamed DMs take the inviter's name,
    // and unnamed rooms/Spaces let the UI show a localized label.
    result.title = try givenTitle(a, room) orelse if (result.is_direct)
        (if (result.inviter_name) |name| if (name.len > 0) name else null else null) orelse
            if (result.inviter) |inviter| localpart(inviter) else ""
    else
        "";
    return result;
}

pub fn localpart(user_id: Text) Text {
    const rest = if (std.mem.startsWith(u8, user_id, "@")) user_id[1..] else user_id;
    return if (std.mem.findScalar(u8, rest, ':')) |colon| rest[0..colon] else rest;
}

/// Also reads the stripped state of an invite, which `community_events.Create.parse` refuses.
fn isSpace(room: *const matrix.SyncStore.Room) !bool {
    const doc = try stateDoc(room, "m.room.create", "") orelse return false;
    defer doc.deinit();
    const content = field(doc.value, "content") orelse return false;
    return std.mem.eql(u8, string(content, "type") orelse "", "m.space");
}

fn isCallRoom(room: *const matrix.SyncStore.Room) !bool {
    const doc = try stateDoc(room, "m.room.create", "") orelse return false;
    defer doc.deinit();
    return Rtc.isCallRoom(string(field(doc.value, "content") orelse return false, "type"));
}

/// The address of the picture of the room, or null without a valid one.
pub fn avatarUrl(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) error{OutOfMemory}!?Text {
    const doc = try stateDoc(room, "m.room.avatar", "") orelse return null;
    defer doc.deinit();
    const uri = matrix.MxcUri.parse(string(field(doc.value, "content") orelse return null, "url") orelse return null) catch return null;
    return try a.dupe(u8, uri.bytes);
}

/// Null too for an event without content, as after a redaction.
fn tombstone(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) error{OutOfMemory}!?Tombstone {
    const doc = try stateDoc(room, "m.room.tombstone", "") orelse return null;
    defer doc.deinit();
    const content = field(doc.value, "content") orelse return null;
    const body = string(content, "body");
    const replacement = try roomIdIn(a, content, "replacement_room");
    if (body == null and replacement == null) return null;
    const sender: ?matrix.UserId = if (string(doc.value, "sender")) |id| matrix.UserId.parseHistorical(id) catch null else null;
    return .{
        .body = try a.dupe(u8, body orelse ""),
        .replacement = replacement,
        .server = if (sender) |user| try a.dupe(u8, user.server.bytes) else null,
    };
}

fn aliasesOf(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) error{OutOfMemory}![]const Text {
    const doc = try stateDoc(room, "m.room.canonical_alias", "") orelse return &.{};
    defer doc.deinit();
    const content = field(doc.value, "content") orelse return &.{};
    var found: std.ArrayList(Text) = .empty;
    if (string(content, "alias")) |alias| if (matrix.RoomAlias.parse(alias)) |_| try found.append(a, try a.dupe(u8, alias)) else |_| {};
    const others = field(content, "alt_aliases") orelse return found.items;
    if (others == .array) for (others.array.items) |other| {
        if (other != .string) continue;
        if (matrix.RoomAlias.parse(other.string)) |_| try found.append(a, try a.dupe(u8, other.string)) else |_| {}
    };
    return found.items;
}

fn topicOf(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) error{OutOfMemory}!Text {
    const doc = try stateDoc(room, "m.room.topic", "") orelse return "";
    defer doc.deinit();
    return try a.dupe(u8, string(field(doc.value, "content") orelse return "", "topic") orelse "");
}

fn predecessorOf(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) error{OutOfMemory}!?Text {
    const doc = try stateDoc(room, "m.room.create", "") orelse return null;
    defer doc.deinit();
    return roomIdIn(a, field(field(doc.value, "content") orelse return null, "predecessor") orelse return null, "room_id");
}

fn roomIdIn(a: std.mem.Allocator, value: std.json.Value, key: Text) error{OutOfMemory}!?Text {
    const id = matrix.RoomId.parse(string(value, key) orelse return null) catch return null;
    return try a.dupe(u8, id.bytes);
}

fn mayAdd(room: *const matrix.SyncStore.Room, me: Text) error{OutOfMemory}!bool {
    const own = matrix.UserId.parseHistorical(me) catch return false;
    // The rules do not depend on the room.
    return try matrix.permissions.check(gpa, room, own, own, .{ .send_state = .{ .event_type = "m.space.child", .state_key = "!any:invalid" } }) != .denied;
}

/// The parsed state event, or null if it is missing or malformed.
fn stateDoc(room: *const matrix.SyncStore.Room, kind: Text, state_key: Text) error{OutOfMemory}!?std.json.Parsed(std.json.Value) {
    const raw = room.stateEvent(kind, state_key) orelse return null;
    return matrix.parseJson(gpa, raw.bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// The row for a change of the pinned messages, or null if it pins nothing. `before` holds the pinned
/// messages up to here where the timeline showed them.
fn pinRow(a: std.mem.Allocator, event: std.json.Value, before: ?std.json.Value) !?Message {
    // Without a state key anyone may send it.
    const state_key = field(event, "state_key") orelse return null;
    if (state_key != .string or state_key.string.len != 0) return null;
    const now = pinnedIn(field(event, "content")) orelse return null;
    const old = if (field(event, "unsigned")) |unsigned| pinnedIn(field(unsigned, "prev_content")) orelse before else before;
    var pin: Message.Pin = .{};
    if (old != null or now.array.items.len == 1) {
        const added = for (0..now.array.items.len) |i| {
            const item = now.array.items[now.array.items.len - 1 - i];
            if (item != .string) continue;
            const known = if (old) |list| for (list.array.items) |other| {
                if (other == .string and std.mem.eql(u8, other.string, item.string)) break true;
            } else false else false;
            if (!known) break item.string;
        } else return null;
        pin.event_id = try a.dupe(u8, added);
    } else if (now.array.items.len == 0) return null;
    var row = try messageEnvelope(a, event, "") orelse return null;
    row.pin = pin;
    return row;
}

fn pinnedIn(content: ?std.json.Value) ?std.json.Value {
    const list = field(content orelse return null, "pinned") orelse return null;
    return if (list == .array) list else null;
}

fn messageFromValue(a: std.mem.Allocator, event: std.json.Value) !?Message {
    const kind = string(event, "type") orelse return null;
    if (std.mem.eql(u8, kind, "m.room.encrypted")) {
        var result = try messageEnvelope(a, event, "Encrypted message") orelse return null;
        result.encrypted = true;
        return result;
    }
    if (!std.mem.eql(u8, kind, "m.room.message")) return null;
    return messageWithContent(a, event, field(event, "content") orelse return null);
}

/// What stands for the content in one line: its body, without what it hides, or the question of a poll.
pub fn contentPreview(a: std.mem.Allocator, content: std.json.Value) error{OutOfMemory}!?Text {
    if (string(content, "formatted_body")) |html| {
        const segments = try Spoilers.parse(a, html);
        if (segments.len > 0) return try Spoilers.masked(a, segments);
    }
    if (string(content, "body")) |body| return body;
    return if (try Polls.parse(a, content)) |poll| poll.question else null;
}

/// The users that the power levels let delete the messages of others.
fn moderators(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, members: []const RoomMember) ![]const Text {
    const levels = try stateDoc(room, "m.room.power_levels", "") orelse return &.{};
    defer levels.deinit();
    const content = field(levels.value, "content") orelse return &.{};
    const needed = level(field(content, "redact")) orelse 50;
    const default = level(field(content, "users_default")) orelse 0;
    const named = field(content, "users") orelse std.json.Value.null;
    var list: std.ArrayList(Text) = .empty;
    for (members) |member| {
        if ((level(field(named, member.user_id)) orelse default) >= needed) try list.append(a, member.user_id);
    }
    return list.items;
}

fn level(value: ?std.json.Value) ?i64 {
    const present = value orelse return null;
    return if (present == .number_string) std.fmt.parseInt(i64, present.number_string, 10) catch null else null;
}

fn messageWithContent(a: std.mem.Allocator, event: std.json.Value, content: std.json.Value) !?Message {
    var result = try messageEnvelope(a, event, string(content, "body") orelse return null) orelse return null;
    result.media = try Media.parse(a, content);
    if (result.media != null and result.media.?.msgtype == .audio) result.waveform = waveform(content);
    if (string(content, "msgtype")) |msgtype| result.msgtype = try a.dupe(u8, msgtype);
    if (string(content, "formatted_body")) |html| try result.setHtml(a, html);
    if (std.mem.eql(u8, result.msgtype orelse "", "m.location")) result.location = try Locations.parse(a, content);
    if (field(content, "m.mentions")) |mentions| {
        if (field(mentions, "room")) |room| result.mentions_room = room == .bool and room.bool;
        if (field(mentions, "user_ids")) |ids| if (ids == .array) {
            var users: std.ArrayList(Text) = .empty;
            for (ids.array.items) |id| if (id == .string) try users.append(a, try a.dupe(u8, id.string));
            result.mentions = users.items;
        };
    }
    return result;
}

/// The picture of a sticker, whose content is that of an image without the type.
fn stickerMedia(a: std.mem.Allocator, content: std.json.Value) !?matrix.media_events.MediaContent {
    if (content != .object) return null;
    var image: std.json.Value = .{ .object = try content.object.clone(a) };
    try image.object.put(a, "msgtype", .{ .string = "m.image" });
    if (string(content, "body") == null) try image.object.put(a, "body", .{ .string = "Sticker" });
    return Media.parse(a, image);
}

/// The SDK keeps numbers as their text, which `parseWaveform` does not know.
fn waveform(content: std.json.Value) ?player_view.Waveform {
    const audio = field(content, "org.matrix.msc1767.audio") orelse return null;
    const samples = field(audio, "waveform") orelse return null;
    if (samples != .array) return null;
    for (samples.array.items) |*sample| if (sample.* == .number_string) {
        const value = std.fmt.parseInt(i64, sample.number_string, 10) catch return null;
        sample.* = .{ .integer = value };
    };
    return player_view.parseWaveform(content);
}

fn messageEnvelope(a: std.mem.Allocator, event: std.json.Value, body: Text) !?Message {
    const stamp = field(event, "origin_server_ts") orelse return null;
    // The SDK preserves JSON numbers as their original tokens.
    if (stamp != .number_string) return null;
    const millis = std.fmt.parseInt(u64, stamp.number_string, 10) catch return null;
    const minutes = millis / 60000;
    return .{
        .sender = try a.dupe(u8, string(event, "sender") orelse return null),
        .body = try a.dupe(u8, body),
        .time = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ minutes / 60 % 24, minutes % 60 }),
        .timestamp_ms = millis,
    };
}

fn message(a: std.mem.Allocator, raw: Text) !?Message {
    var doc = matrix.parseJson(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer doc.deinit();
    return messageFromValue(a, doc.value);
}

fn unsignedTransactionId(a: std.mem.Allocator, raw: Text) !?Text {
    var doc = matrix.parseJson(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer doc.deinit();
    const unsigned = field(doc.value, "unsigned") orelse return null;
    const txn = string(unsigned, "transaction_id") orelse return null;
    return try a.dupe(u8, txn);
}

/// Immutable session identity for opening the SQLite cache without reading mutable tokens.
pub const CacheKey = struct {
    root: Text,
    base_url: Text,
    user_id: Text,
    device_id: Text,

    pub fn fromSession(root: Text, s: *const Session) error{NoDevice}!CacheKey {
        return .{
            .root = root,
            .base_url = s.base_url,
            .user_id = s.user_id,
            .device_id = s.device_id orelse return error.NoDevice,
        };
    }

    /// `<root>/zatrix/<device hash><suffix>`, allocated with `c_allocator`.
    pub fn path(self: CacheKey, suffix: Text) error{OutOfMemory}![]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_]Text{ self.base_url, self.user_id, self.device_id }) |part| {
            hash.update(part);
            hash.update(&.{0});
        }
        const name = std.fmt.bytesToHex(hash.finalResult(), .lower);
        const file = try std.mem.concat(gpa, u8, &.{ &name, suffix });
        defer gpa.free(file);
        return std.fs.path.join(gpa, &.{ self.root, "zatrix", file });
    }

    pub fn open(self: CacheKey, io: std.Io) !Store {
        if (!std.fs.path.isAbsolute(self.root)) return error.NoDataDir;
        const dir = try std.fs.path.join(gpa, &.{ self.root, "zatrix" });
        defer gpa.free(dir);
        const permissions: std.Io.Dir.Permissions = if (@hasDecl(std.Io.Dir.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
        const directory = try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{ .permissions = permissions, .open_options = .{ .follow_symlinks = false, .iterate = true } });
        defer directory.close(io);
        if (@hasDecl(std.Io.Dir.Permissions, "fromMode")) try directory.setPermissions(io, permissions);
        const file = try self.path(".sqlite");
        defer gpa.free(file);
        return Store.open(io, gpa, file, .{ .user_id = self.user_id, .device_id = self.device_id });
    }

    pub fn markDeviceRefresh(self: CacheKey, io: std.Io) !void {
        const file_path = try self.path(".device_refresh");
        defer gpa.free(file_path);
        const file = try std.Io.Dir.cwd().createFile(io, file_path, .{ .truncate = true });
        file.close(io);
    }

    pub fn hasDeviceRefresh(self: CacheKey, io: std.Io) bool {
        const file_path = self.path(".device_refresh") catch return false;
        defer gpa.free(file_path);
        std.Io.Dir.cwd().access(io, file_path, .{}) catch return false;
        return true;
    }

    pub fn clearDeviceRefresh(self: CacheKey, io: std.Io) void {
        const file_path = self.path(".device_refresh") catch return;
        defer gpa.free(file_path);
        std.Io.Dir.cwd().deleteFile(io, file_path) catch {};
    }
};

pub const Worker = struct {
    const SaveStatus = enum { unchanged, saved, failed };
    const FlagUpdate = enum { unchanged, set, clear };

    const OwnedCacheKey = struct {
        root: []u8,
        base_url: []u8,
        user_id: []u8,
        device_id: []u8,

        fn fromKey(key: CacheKey) !OwnedCacheKey {
            const root = try gpa.dupe(u8, key.root);
            errdefer gpa.free(root);
            const base_url = try gpa.dupe(u8, key.base_url);
            errdefer gpa.free(base_url);
            const user_id = try gpa.dupe(u8, key.user_id);
            errdefer gpa.free(user_id);
            const device_id = try gpa.dupe(u8, key.device_id);
            return .{ .root = root, .base_url = base_url, .user_id = user_id, .device_id = device_id };
        }

        fn asKey(self: *const OwnedCacheKey) CacheKey {
            return .{ .root = self.root, .base_url = self.base_url, .user_id = self.user_id, .device_id = self.device_id };
        }

        fn deinit(self: *OwnedCacheKey) void {
            gpa.free(self.root);
            gpa.free(self.base_url);
            gpa.free(self.user_id);
            gpa.free(self.device_id);
            self.* = undefined;
        }
    };

    pub const EnqueueStatus = enum { pending, acked, failed };

    /// How a text differs from an ordinary message.
    pub const TextStyle = struct {
        msgtype: matrix.send.MessageType = .text,
        /// Sent instead of the HTML of the Markdown in the text.
        html: ?Text = null,
        /// Users to notify besides those whose IDs are in the text, as the members of a role.
        mentions: []const Text = &.{},
    };

    pub const PendingCommand = union(enum) {
        enqueue: struct {
            request_id: u64,
            room_id: []u8,
            body: []u8,
            msgtype: matrix.send.MessageType = .text,
            html: ?[]u8 = null,
            /// `TextStyle.mentions`, with spaces between them.
            mentions: []u8 = &.{},
            /// Null to make one off the UI thread.
            transaction_id: ?[32]u8 = null,
            status: EnqueueStatus = .pending,
        },
        dismiss: []u8,

        fn deinit(self: *PendingCommand) void {
            switch (self.*) {
                .enqueue => |e| {
                    gpa.free(e.room_id);
                    gpa.free(e.body);
                    if (e.html) |html| gpa.free(html);
                    gpa.free(e.mentions);
                },
                .dismiss => |txn| gpa.free(txn),
            }
            self.* = undefined;
        }
    };

    const SyncPollResult = union(enum) {
        updated: struct {
            update: matrix.SyncClient.Update,
            connection_reset: bool = false,
            suppress_notifications: bool = false,
            list_totals: SlidingSync.ListTotals = .{},
            live_rooms: []SlidingSync.LiveRoom = &.{},
            fell_back_to_v3: bool = false,
        },
        /// Server expired the sliding sync `pos` (`400 M_UNKNOWN_POS`).
        sliding_reset: struct {
            had_pos: bool,
            failure: matrix.sync.Failure,
        },
        failed: matrix.sync.Failure,
        canceled,
        transport_failed,

        pub fn deinit(self: *SyncPollResult) void {
            switch (self.*) {
                .updated => |*u| {
                    u.update.deinit(gpa);
                    SlidingSync.freeLiveRooms(u.live_rooms);
                },
                .sliding_reset => |*r| r.failure.deinit(),
                .failed => |*f| f.deinit(),
                .canceled, .transport_failed => {},
            }
            self.* = .canceled;
        }
    };

    /// Result of sending the outbox: why messages had to stay in it, if they did.
    const OutboxReport = union(enum) { unchanged, finished: ?Action.Failure };

    const TypingUpdate = struct {
        room_id: []u8,
        user_ids: [][]u8,

        fn deinit(self: *TypingUpdate) void {
            gpa.free(self.room_id);
            for (self.user_ids) |u| gpa.free(u);
            gpa.free(self.user_ids);
            self.* = undefined;
        }
    };

    const WorkResult = struct {
        kind: union(enum) {
            rooms: struct {
                snapshot: Rooms,
                synced: bool,
                verified: bool,
                outbox_changed: bool = false,
            },
            offline: struct {
                outbox_changed: bool = false,
                /// How long the server asked to wait.
                retry_after_ms: u64 = 0,
            },
            storage_failed,
            session_invalid: Text,
            retry_sync,
        },
        /// For a step that ends without rooms.
        verified: bool = false,
        save_status: SaveStatus = .unchanged,
        outbox_dirty_update: FlagUpdate = .unchanged,
        reconcile_needed_update: FlagUpdate = .unchanged,
        sliding_probe: ?SlidingSync.ProbeResult = null,
        completed_commands: std.ArrayList(PendingCommand) = .empty,
        completed_actions: std.ArrayList(Action) = .empty,
        verifications: ?Verifications = null,
        typing_updates: std.ArrayList(TypingUpdate) = .empty,
        receipts: Receipts = .{},
        presence: Presence = .{},
        outbox_report: OutboxReport = .unchanged,
        notices: Notices.List = .empty,
        calls: CallSignaling.Batch = .{},

        fn deinit(self: *WorkResult) void {
            Notices.free(&self.notices);
            self.calls.deinit();
            if (self.kind == .rooms) self.kind.rooms.snapshot.deinit();
            freeCommandList(&self.completed_commands);
            freeActionList(&self.completed_actions);
            for (self.typing_updates.items) |*tu| tu.deinit();
            self.typing_updates.deinit(gpa);
            self.receipts.deinit();
            self.presence.deinit();
            if (self.verifications) |*snapshot| snapshot.deinit();
            self.* = .{ .kind = .storage_failed };
        }
    };

    const ActiveJob = union(enum) {
        none,
        work: struct {
            future: std.Io.Future(WorkResult),
            local_only: bool,
        },
        sync_poll: std.Io.Future(SyncPollResult),
    };

    const WorkContext = struct {
        // `std.Io.Threaded` of Zig 0.17.1 reserves too little for a result that is aligned more strictly
        // than the arguments of its job, and the result then overwrites what follows.
        root: Text align(@alignOf(WorkResult)),
        session: *Session,
        store: SecretStore,
        remembered: bool,
        oauth: ?session_mod.OAuth,
        local_only: bool,
        cache_only: bool,
        need_verify: bool,
        verify_only: bool = false,
        probe_sliding: bool = false,
        retry_token_save: bool,
        reconcile_needed: bool,
        sync_retried_after_refresh: bool = false,
        refresh: bool = false,
        hold_outbox: bool = false,
        commands: std.ArrayList(PendingCommand) = .empty,
        actions: std.ArrayList(Action) = .empty,
        sync_update: ?matrix.SyncClient.Update = null,
        live_rooms: []SlidingSync.LiveRoom = &.{},
        connection_reset: bool = false,
        suppress_notifications: bool = false,
        sync_failure: ?matrix.sync.Failure = null,
        outbox_report: OutboxReport = .unchanged,
    };

    /// Called on the thread of a job once it is done, so that the UI thread polls. Set it before the first
    /// poll. It stays when the worker is deinitialized, and nothing calls it after that.
    wake: Wake = .{},
    /// Of the session that `poll` gets. The owner of the session lends it before the first poll.
    oauth: ?session_mod.OAuth = null,
    http: ?matrix.HttpClient = null,
    client: ?matrix.SyncClient = null,
    /// Of the store of `client`. Used by work steps only.
    pieces: Pieces = .{},
    last_key: ?OwnedCacheKey = null,
    done: std.atomic.Value(bool) = .init(false),
    active_job: ActiveJob = .none,
    commands: std.ArrayList(PendingCommand) = .empty,
    next_request_id: u64 = 1,
    completed_commands: std.ArrayList(PendingCommand) = .empty,
    actions: std.ArrayList(Action) = .empty,
    completed_actions: std.ArrayList(Action) = .empty,
    /// Keys of this device. Set `Reader.crypto` to it, so that timelines are decrypted.
    crypto: Crypto = .{},
    media: Media = .{},
    /// Known verification flows. Show `received` ones to the user.
    verifications: Verifications = .{},
    /// Why queued messages wait, with the delay that the server asked for. Cleared by `retry`.
    outbox_failure: ?Action.Failure = null,
    /// A media transfer found that the access token expired.
    refresh_needed: bool = false,
    pending_sync_update: ?matrix.SyncClient.Update = null,
    pending_live_rooms: []SlidingSync.LiveRoom = &.{},
    pending_connection_reset: bool = false,
    pending_suppress_notifications: bool = false,
    pending_sync_failure: ?matrix.sync.Failure = null,
    /// MSC4186 Simplified Sliding Sync mode, progressive window, and active room subscription.
    sliding: SlidingSync.State = .{},
    sync_retried_after_refresh: bool = false,
    reconcile_needed: bool = true,
    // Single-owner (UI thread only): updated solely in `retry()` and `applyWorkResult()`.
    outbox_dirty: bool = true,
    retry_requested: bool = false,
    /// The worker reconnected by itself after a message failed. The failed one waits for Retry, or for
    /// the next message, and those behind it keep their order.
    outbox_held: bool = false,
    rooms: Rooms = .{},
    /// Syncs applied to `rooms`.
    syncs: u64 = 0,
    /// Grows whenever `rooms` is replaced.
    room_changes: u64 = 0,
    typing_rooms: std.StringHashMapUnmanaged([][]u8) = .empty,
    receipts: Receipts = .{},
    presence: Presence = .{},
    /// What every sync says about the user, who chose it. A sync that says nothing marks them online.
    sync_presence: ?Presence.State = null,
    /// False if the server calls the user offline while they sync, so what it says of others counts for nothing.
    has_presence: bool = true,
    /// What to notify since the UI last took it. Free with `Notices.free`.
    notices: Notices.List = .empty,
    /// Call events since the UI last took them, by sync.
    calls: std.ArrayList(CallSignaling.Batch) = .empty,
    /// The first sync of a worker brings what happened while it did not run, so it notifies nothing, and no
    /// call rings.
    notify_armed: bool = false,
    /// A `focus_moderation` action that owns its request. Used by work steps only.
    moderation_focus: ?Action = null,
    ready: bool = false,
    loaded: bool = false,
    offline: bool = false,
    /// Attempts to reconnect since the last sync or Retry.
    reconnects: u8 = 0,
    /// When the next one starts. Set by the first poll that finds the worker offline.
    reconnect_at: ?std.Io.Timestamp = null,
    /// The server asked to wait at least this long.
    server_delay_ms: u64 = 0,
    storage_failed: bool = false,
    verified: bool = true,
    invalid_reason: ?Text = null,
    save_warning: bool = false,
    pending_token_save: bool = false,
    token_expires_at: ?std.Io.Timestamp = null,
    deadline_initialized: bool = false,

    pub fn setSubscribedRoom(self: *Worker, room_id: ?Text) void {
        self.sliding.setActiveRoom(room_id);
    }

    pub fn hasFailed(self: *const Worker) bool {
        return self.offline or self.storage_failed or self.invalid_reason != null;
    }

    pub fn hasPendingCommands(self: *const Worker) bool {
        return self.commands.items.len > 0 or self.pending_sync_update != null or self.pending_sync_failure != null;
    }

    pub fn hasPendingActions(self: *const Worker) bool {
        return self.actions.items.len > 0;
    }

    pub fn takeCompletedCommands(self: *Worker) std.ArrayList(PendingCommand) {
        const out = self.completed_commands;
        self.completed_commands = .empty;
        return out;
    }

    /// Finished actions in no particular order. Read `outcome`, then free them with `freeActionList`.
    pub fn takeCompletedActions(self: *Worker) std.ArrayList(Action) {
        const out = self.completed_actions;
        self.completed_actions = .empty;
        return out;
    }

    pub fn freeActionList(actions: *std.ArrayList(Action)) void {
        for (actions.items) |*action| action.deinit();
        actions.deinit(gpa);
        actions.* = .empty;
    }

    /// Queues `request`, which is copied, and returns the ID of its action.
    /// ponytail: each action interrupts the sync long poll. Batch receipts if that costs too much.
    pub fn submit(self: *Worker, request: Action.Request) ?u64 {
        if (self.storage_failed or self.invalid_reason != null) return null;
        var action = Action.init(self.next_request_id, request) catch return null;
        self.enqueueAction(action) catch {
            action.deinit();
            return null;
        };
        self.next_request_id += 1;
        return action.id;
    }

    /// Takes over `task`, also if this fails. Its result comes with the ID that the session gave it.
    pub fn submitRtc(self: *Worker, task: Rtc.RtcSession.Task) error{Refused}!void {
        var action: Action = .{ .id = self.next_request_id, .arena = task.arena, .request = .{ .rtc_task = .{ .id = task.id, .job = task.job } } };
        errdefer action.deinit();
        if (self.storage_failed or self.invalid_reason != null) return error.Refused;
        self.enqueueAction(action) catch return error.Refused;
        self.next_request_id += 1;
    }

    /// Takes everyone off the counts whose time in a call is over. No sync tells that. Returns when to ask
    /// again.
    pub fn expireCalls(self: *Worker, now_ms: u64) ?u64 {
        var next: ?u64 = null;
        // The list is in the arena of this snapshot. What the rooms point to is shared, and stays as it is.
        for (@constCast(self.rooms.items)) |*room| if (room.call) |*call| {
            if ((call.ends_ms orelse continue) <= now_ms) {
                var roster = Rtc.rosterOf(gpa, call.members, now_ms) catch continue;
                defer roster.deinit();
                call.ends_ms = roster.nextExpiry();
                room.rtc = room.callSummary(roster.summary());
            }
            const at = call.ends_ms orelse continue;
            next = @min(next orelse at, at);
        };
        return next;
    }

    fn enqueueAction(self: *Worker, action: Action) !void {
        if (action.request.isTransfer()) return self.media.submit(action);
        try self.actions.insert(gpa, if (CallSignaling.isUrgent(action.request)) CallSignaling.placeIn(self.actions.items) else self.actions.items.len, action);
    }

    /// Queues a failed action again. An uploaded file is not uploaded twice, and its event keeps its
    /// transaction ID. Returns false, and leaves the action to the caller, if its secrets are wiped.
    pub fn retryAction(self: *Worker, action: Action) bool {
        if (action.hasSecrets()) return false;
        var again = action;
        again.outcome = null;
        self.enqueueAction(again) catch return false;
        return true;
    }

    /// Stops a waiting action or a media transfer, which then completes as canceled.
    pub fn cancelAction(self: *Worker, io: std.Io, id: u64) bool {
        for (self.actions.items, 0..) |action, index| if (action.id == id) {
            var canceled = self.actions.orderedRemove(index);
            canceled.fail(.canceled);
            self.completeAction(canceled);
            return true;
        };
        return self.media.cancel(io, id);
    }

    fn completeAction(self: *Worker, action: Action) void {
        var owned = action;
        owned.wipeSecrets();
        self.completed_actions.append(gpa, owned) catch owned.deinit();
    }

    pub fn createRoom(self: *Worker, request: Action.CreateRoom) ?u64 {
        return self.submit(.{ .create_room = request });
    }

    pub fn joinRoom(self: *Worker, request: matrix.rooms.JoinRequest) ?u64 {
        return self.submit(.{ .join_room = request });
    }

    pub fn leaveRoom(self: *Worker, room_id: Text) ?u64 {
        return self.submit(.{ .leave_room = .{ .room_id = room_id } });
    }

    pub fn inviteUser(self: *Worker, room_id: Text, user_id: Text) ?u64 {
        return self.submit(.{ .invite_user = .{ .room_id = room_id, .user_id = user_id } });
    }

    pub fn setTyping(self: *Worker, room_id: Text, typing: bool) ?u64 {
        return self.submit(.{ .set_typing = .{ .room_id = room_id, .typing = typing } });
    }

    pub fn sendReceipt(self: *Worker, receipt: matrix.rooms.Receipt) ?u64 {
        return self.submit(.{ .send_receipt = receipt });
    }

    pub fn setReadMarkers(self: *Worker, markers: matrix.rooms.ReadMarkers) ?u64 {
        return self.submit(.{ .set_read_markers = markers });
    }

    pub fn uploadFilter(self: *Worker, filter_json: Text) ?u64 {
        return self.submit(.{ .upload_filter = filter_json });
    }

    /// Fetches one page of the newest gap that `Reader.has_server_gap` reports.
    pub fn backfillRoom(self: *Worker, room_id: Text) ?u64 {
        return self.submit(.{ .backfill_room = .{ .room_id = room_id } });
    }

    pub fn isBusy(self: *const Worker) bool {
        return self.active_job != .none or self.media.isBusy();
    }

    /// Seconds until `poll` has to run again, or null if it has nothing to wait for. A job that runs calls
    /// `wake`, so nobody polls for it. The tokens and the keys that a time limits are looked at whenever a
    /// long poll returns.
    pub fn nextPoll(self: *const Worker) ?f32 {
        const at_once = 0.01;
        if (self.invalid_reason != null) return null;
        // Only the session is checked without the cache.
        if (self.storage_failed) return if (self.active_job != .none) wake_check_s else if (!self.verified and !self.offline) at_once else null;
        const has_work = self.commands.items.len > 0 or self.actions.items.len > 0;
        switch (self.active_job) {
            // It takes what waits only after this one.
            .work => {},
            .sync_poll => if (has_work or self.refresh_needed or self.retry_requested or (self.sliding.mode == .enabled and self.sliding.subscription_dirty)) return at_once,
            .none => if (has_work or self.pending_sync_update != null or !self.offline or !self.loaded) return at_once,
        }
        const can_start = self.active_job != .work and self.loaded and !self.refresh_needed and self.http != null;
        if (self.media.needsPoll(can_start)) return at_once;
        return if (self.isBusy()) wake_check_s else null;
    }
    /// The system can refuse a wake, as when the queue of a window is full.
    const wake_check_s = 30;

    pub fn isSyncWaiting(self: *const Worker) bool {
        return self.active_job == .sync_poll;
    }

    pub fn startOffline(self: *Worker) void {
        self.offline = true;
        self.verified = false;
    }

    /// Also true while an attempt to reconnect runs, when `offline` is not set, so that what tells the
    /// user does not come and go with each one.
    pub fn isConnectionLost(self: *const Worker) bool {
        return self.offline or self.reconnects > 0;
    }

    /// Seconds until `poll` has to run to reconnect. Null if nothing is planned.
    pub fn reconnectIn(self: *const Worker, io: std.Io) ?f32 {
        if (!self.offline or self.storage_failed or self.invalid_reason != null) return null;
        const at = self.reconnect_at orelse return 1;
        const left = std.Io.Timestamp.now(io, .awake).durationTo(at).toMilliseconds();
        return @as(f32, @floatFromInt(@max(left, 50))) / std.time.ms_per_s;
    }

    /// Plans the next attempt to reconnect, or returns true once it is due. The random part keeps
    /// accounts and devices from asking all at once.
    fn startReconnect(self: *Worker, io: std.Io) bool {
        const now = std.Io.Timestamp.now(io, .awake);
        const at = self.reconnect_at orelse {
            var random: u64 = undefined;
            io.random(std.mem.asBytes(&random));
            const policy: matrix.RetryPolicy = .{ .initial_delay_ms = 1000, .max_delay_ms = 30_000 };
            const delay_ms = @min(@max(policy.backoffDelayMs(self.reconnects, random), self.server_delay_ms), std.time.ms_per_day);
            self.server_delay_ms = 0;
            self.reconnect_at = now.addDuration(.fromMilliseconds(@intCast(delay_ms)));
            return false;
        };
        if (now.nanoseconds < at.nanoseconds) return false;
        self.reconnect_at = null;
        self.reconnects +|= 1;
        self.offline = false;
        self.sliding.retryProbe();
        // One that waits for the keys was never sent.
        if (self.outbox_failure) |failure| if (failure.kind != .crypto_unavailable) {
            self.outbox_held = true;
        };
        return true;
    }

    pub fn retry(self: *Worker) void {
        self.offline = false;
        self.reconnects = 0;
        self.reconnect_at = null;
        self.server_delay_ms = 0;
        self.storage_failed = false;
        self.outbox_dirty = true;
        self.outbox_held = false;
        self.sync_retried_after_refresh = false;
        self.outbox_failure = null;
        self.sliding.retryProbe();
        self.sliding.unknown_pos_retried = false;
        self.crypto.retry();
        if (self.active_job != .none) self.retry_requested = true;
    }

    fn enqueueTextAlloc(self: *Worker, room_id: Text, body: Text, transaction_id: ?[32]u8, style: TextStyle) !u64 {
        if (self.storage_failed) return error.StorageFailed;
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) return error.InvalidMessage;
        if (!matrix.send.isValid(.{ .room_id = room_id, .transaction_id = "0", .body = body })) return error.InvalidMessage;
        const room_copy = try gpa.dupe(u8, room_id);
        errdefer gpa.free(room_copy);
        const body_copy = try gpa.dupe(u8, body);
        errdefer gpa.free(body_copy);
        const html_copy = if (style.html) |html| try gpa.dupe(u8, html) else null;
        errdefer if (html_copy) |html| gpa.free(html);
        const mentions = try std.mem.join(gpa, " ", style.mentions);
        errdefer gpa.free(mentions);
        const request_id = self.next_request_id;
        try self.commands.append(gpa, .{ .enqueue = .{
            .request_id = request_id,
            .room_id = room_copy,
            .body = body_copy,
            .msgtype = style.msgtype,
            .html = html_copy,
            .mentions = mentions,
            .transaction_id = transaction_id,
        } });
        self.next_request_id += 1;
        if (!self.isConnectionLost()) self.outbox_held = false;
        return request_id;
    }

    /// Queues an outgoing text message to be persisted and sent off the UI thread.
    /// Returns a request ID acknowledged in `acked_enqueues` or `failed_enqueues` after SQLite runs.
    pub fn enqueueText(self: *Worker, room_id: Text, body: Text) ?u64 {
        return self.enqueueTextAlloc(room_id, body, null, .{}) catch null;
    }

    /// As `enqueueText`, under a transaction ID that the caller already shows.
    pub fn enqueueTextAs(self: *Worker, room_id: Text, body: Text, transaction_id: [32]u8, style: TextStyle) ?u64 {
        return self.enqueueTextAlloc(room_id, body, transaction_id, style) catch null;
    }

    fn dismissOutboxAlloc(self: *Worker, transaction_id: Text) !void {
        if (self.storage_failed or transaction_id.len == 0) return error.InvalidMessage;
        const txn_copy = try gpa.dupe(u8, transaction_id);
        errdefer gpa.free(txn_copy);
        try self.commands.append(gpa, .{ .dismiss = txn_copy });
    }

    /// Queues deletion of a failed or obsolete outbox entry off the UI thread.
    pub fn dismissOutbox(self: *Worker, transaction_id: Text) bool {
        self.dismissOutboxAlloc(transaction_id) catch return false;
        return true;
    }

    /// Currently typing user IDs in `room_id` (excluding the signed-in user).
    pub fn roomTyping(self: *const Worker, room_id: Text) []const []const u8 {
        const list = self.typing_rooms.get(room_id) orelse return &.{};
        return @ptrCast(list);
    }

    /// Null too for a user whose presence is hidden, because they are ignored or it may be old.
    pub fn presenceOf(self: *const Worker, user_id: Text) ?Presence.Entry {
        if (self.offline or Ignored.has(self.rooms.ignored, user_id)) return null;
        return self.presence.users.get(user_id);
    }

    /// Keeps what a finished request says about presence.
    fn notePresence(self: *Worker, action: *const Action, now_ms: i64) void {
        const me = if (self.last_key) |key| key.user_id else return;
        switch (action.request) {
            .get_presence => |r| if (action.outcome.? == .presence) {
                const status = action.outcome.?.presence;
                if (std.mem.eql(u8, r.user_id, me)) self.has_presence = status.presence != .offline or self.sync_presence != null;
                if (self.has_presence) self.presence.put(r.user_id, status, now_ms) catch {};
            },
            .set_presence => |r| if (action.outcome.? == .done) {
                self.sync_presence = if (r.presence == .online) null else r.presence;
                const known = if (self.presence.users.get(me)) |entry| entry.status_msg else null;
                self.presence.put(me, .{ .presence = r.presence, .status_msg = if (r.status_msg) |text| @constCast(text) else known }, now_ms) catch {};
            },
            else => {},
        }
    }

    fn extractMembers(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, avatars: *std.StringHashMapUnmanaged(Text)) ![]const RoomMember {
        var list: std.ArrayList(RoomMember) = .empty;
        for (room.state.keys(), room.state.values()) |key, event| {
            if (!std.mem.eql(u8, key.event_type, "m.room.member")) continue;
            if (key.state_key.len == 0) continue;
            var doc = matrix.parseJson(gpa, event.bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer doc.deinit();
            const content = field(doc.value, "content") orelse continue;
            const membership = string(content, "membership") orelse continue;
            // Who asks to join shows with their picture too.
            if (std.mem.eql(u8, membership, "knock")) if (string(content, "avatar_url")) |url| try avatars.put(a, try a.dupe(u8, key.state_key), try a.dupe(u8, url));
            if (!std.mem.eql(u8, membership, "join")) continue;
            const user_copy = try a.dupe(u8, key.state_key);
            const display_copy: ?Text = if (string(content, "displayname")) |dn| try a.dupe(u8, dn) else null;
            try list.append(a, .{ .user_id = user_copy, .display_name = display_copy });
            if (string(content, "avatar_url")) |url| if (url.len > 0) try avatars.put(a, user_copy, try a.dupe(u8, url));
        }
        std.mem.sort(RoomMember, list.items, {}, struct {
            fn less(_: void, x: RoomMember, y: RoomMember) bool {
                const xn = x.display_name orelse x.user_id;
                const yn = y.display_name orelse y.user_id;
                const order = std.ascii.orderIgnoreCase(xn, yn);
                if (order != .eq) return order == .lt;
                return std.ascii.lessThanIgnoreCase(x.user_id, y.user_id);
            }
        }.less);
        return list.items;
    }

    fn extractPinnedEventIds(a: std.mem.Allocator, room: *const matrix.SyncStore.Room) ![]const Text {
        const raw = room.stateEvent("m.room.pinned_events", "") orelse return &.{};
        var doc = matrix.parseJson(gpa, raw.bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return &.{},
        };
        defer doc.deinit();
        const content = field(doc.value, "content") orelse return &.{};
        const pinned = field(content, "pinned") orelse return &.{};
        if (pinned != .array) return &.{};
        var list: std.ArrayList(Text) = .empty;
        for (pinned.array.items) |item| {
            if (item == .string and item.string.len > 0) {
                try list.append(a, try a.dupe(u8, item.string));
            }
        }
        return list.items;
    }

    fn extractTypingUpdates(update: *const matrix.SyncClient.Update, self_user: Text) std.ArrayList(TypingUpdate) {
        var out: std.ArrayList(TypingUpdate) = .empty;
        const batch = update.response.batch();
        const join_map = batch.rooms.join.map;
        for (join_map.keys(), join_map.values()) |room_id, joined| {
            var latest: ?[][]u8 = null;
            for (joined.ephemeral.events) |raw| {
                var doc = matrix.parseJson(gpa, raw.bytes) catch continue;
                defer doc.deinit();
                const kind = string(doc.value, "type") orelse continue;
                if (!std.mem.eql(u8, kind, "m.typing")) continue;
                const content = field(doc.value, "content") orelse continue;
                const ids_val = field(content, "user_ids") orelse continue;
                if (ids_val != .array) continue;
                var list: std.ArrayList([]u8) = .empty;
                var list_ok = true;
                for (ids_val.array.items) |item| {
                    if (item != .string or item.string.len == 0) continue;
                    if (std.mem.eql(u8, item.string, self_user)) continue;
                    const duped = gpa.dupe(u8, item.string) catch {
                        list_ok = false;
                        break;
                    };
                    list.append(gpa, duped) catch {
                        gpa.free(duped);
                        list_ok = false;
                        break;
                    };
                }
                if (!list_ok) {
                    for (list.items) |u| gpa.free(u);
                    list.deinit(gpa);
                    continue;
                }
                const owned = list.toOwnedSlice(gpa) catch {
                    for (list.items) |u| gpa.free(u);
                    list.deinit(gpa);
                    continue;
                };
                if (latest) |prev| {
                    for (prev) |u| gpa.free(u);
                    gpa.free(prev);
                }
                latest = owned;
            }
            if (latest) |user_ids| {
                const rid = gpa.dupe(u8, room_id) catch {
                    for (user_ids) |u| gpa.free(u);
                    gpa.free(user_ids);
                    continue;
                };
                out.append(gpa, .{ .room_id = rid, .user_ids = user_ids }) catch {
                    gpa.free(rid);
                    for (user_ids) |u| gpa.free(u);
                    gpa.free(user_ids);
                };
            }
        }
        return out;
    }

    /// Keeps the focus of the moderation panel, so that every snapshot answers for it.
    fn focusModeration(self: *Worker, id: u64, focus: Moderation.Focus) !Action.Outcome {
        const next = try Action.init(id, .{ .focus_moderation = focus });
        if (self.moderation_focus) |*old| old.deinit();
        self.moderation_focus = next;
        return .done;
    }

    /// What rooms take from the account data.
    const AccountRules = struct {
        arena: std.heap.ArenaAllocator = .init(gpa),
        rules: ?matrix.push_rules.Ruleset = null,
        direct: std.StringHashMapUnmanaged(Text) = .empty,
        sections: []const ElementSections.Section = &.{},

        fn read(self: *AccountRules, store: *const matrix.SyncStore) !void {
            self.rules = try PushRules.ruleset(self.arena.allocator(), store);
            self.direct = try Direct.rooms(self.arena.allocator(), store);
            self.sections = try ElementSections.list(self.arena.allocator(), store);
        }
    };

    fn buildMembers(stored: *const matrix.SyncStore.Room) !*Piece {
        const piece: *Piece = try .create();
        errdefer piece.release();
        var avatars: std.StringHashMapUnmanaged(Text) = .empty;
        const list = try extractMembers(piece.arena.allocator(), stored, &avatars);
        piece.value = .{ .members = .{ .list = list, .avatars = avatars } };
        return piece;
    }

    /// Reads only `stored`, `account`, the clock and the session. Whatever else it is given to read has to
    /// be in `Pieces.forget` too.
    fn buildRoom(room_id: Text, stored: *const matrix.SyncStore.Room, members_piece: *Piece, account: *const AccountRules, session: *const Session, now_ms: u64) !*Piece {
        const piece: *Piece = try .create();
        errdefer piece.release();
        piece.base = members_piece.hold();
        const members = members_piece.value.members;
        const a = piece.arena.allocator();
        const id = try a.dupe(u8, room_id);
        const other = account.direct.get(id);
        const peer: Peer = if (other) |user| try directPeer(a, stored, user) else .{};
        const tags = try RoomActions.tags(a, stored);
        var custom: std.ArrayList(Text) = .empty;
        for (tags.custom) |tag| {
            if (!ElementSections.isTag(tag) or ElementSections.indexOf(account.sections, tag) != null) try custom.append(a, tag);
        }
        const is_space = try isSpace(stored);
        var room: Room = .{
            .id = id,
            .title = try givenTitle(a, stored) orelse peer.name orelse try title(a, stored, id),
            .aliases = try aliasesOf(a, stored),
            .topic = try topicOf(a, stored),
            .direct_user = if (other) |user| try a.dupe(u8, user) else null,
            .direct_left = peer.left,
            .encrypted = Crypto.isEncrypted(stored),
            .notification_count = stored.notification_count,
            .highlight_count = stored.highlight_count,
            .joined_member_count = @max(stored.joined_member_count, members.list.len),
            .notify_mode = if (account.rules) |r| PushRules.mode(r, id) else null,
            .members = members.list,
            .avatars = members.avatars,
            .pinned_event_ids = try extractPinnedEventIds(a, stored),
            .last_event_id = if (stored.recent_event_ids.getLastOrNull()) |event_id| try a.dupe(u8, event_id) else null,
            .moderators = try moderators(a, stored, members.list),
            .favourite = tags.favourite,
            .favourite_order = tags.favourite_order,
            .low_priority = tags.low_priority,
            .tags = custom.items,
            .avatar_url = try avatarUrl(a, stored),
            .marked_unread = try RoomActions.isMarkedUnread(stored),
            .tombstone = try tombstone(a, stored),
            .predecessor = try predecessorOf(a, stored),
            .packs = try Emotes.ofRoom(a, stored, id, is_space),
            .shares = try Locations.ofRoom(a, stored),
        };
        // The first event says what a room is, and any but a Space can have a call.
        if (!is_space and stored.stateEvent("m.room.create", "") != null) {
            const state, const summary = try Rtc.readState(a, stored, session.user_id, session.device_id orelse "", now_ms);
            room.is_call = try isCallRoom(stored);
            room.call = state;
            room.rtc = room.callSummary(summary);
        }
        piece.value = .{ .room = .{ .room = room, .is_space = is_space } };
        return piece;
    }

    /// Time alone can change who is in a call.
    fn isTimed(piece: *const Piece, stored: *const matrix.SyncStore.Room) bool {
        const call = piece.value.room.room.call orelse return false;
        return call.ends_ms != null or stored.sticky.items.len > 0;
    }

    /// The piece of each joined Space has to be there.
    fn buildSpaces(client: *const matrix.SyncClient, known: []const Pieces.Known) !*Piece {
        const piece: *Piece = try .create();
        errdefer piece.release();
        const a = piece.arena.allocator();
        var spaces: std.ArrayList(Space) = .empty;
        for (client.store.rooms.values(), known) |*stored, pieces| {
            const found = (pieces.room orelse continue).value.room;
            if (!found.is_space) continue;
            const room = found.room;
            const id = room.id;
            // ponytail: one walk per space, O(spaces x tree). Cache by sync position if accounts with many spaces lag.
            var tree = try matrix.spaces.walk(gpa, &client.store, id, .{ .max_depth = max_space_depth });
            defer tree.deinit();
            var below: std.array_hash_map.String(void) = .empty;
            var children: std.ArrayList(SpaceChild) = .empty;
            for (tree.nodes[1..]) |node| {
                if (std.mem.eql(u8, node.room_id, id)) continue;
                const child = try a.dupe(u8, node.room_id);
                try below.put(a, child, {});
                if (node.depth == 1) try children.append(a, .{
                    .id = child,
                    .order = if (node.link.?.order) |order| try a.dupe(u8, order) else null,
                    .suggested = node.link.?.suggested,
                });
            }
            try spaces.append(a, .{
                .id = id,
                .title = room.title,
                .avatar_url = room.avatar_url,
                .room = room,
                .reachable = below.keys(),
                .children = children.items,
                .favourite = room.favourite,
                .favourite_order = room.favourite_order,
                .can_add = try mayAdd(stored, client.session.user_id),
            });
        }
        std.mem.sort(Space, spaces.items, {}, Space.isBefore);
        for (spaces.items, 0..) |*space, index| {
            space.top_level = for (spaces.items, 0..) |other, other_index| {
                if (other_index != index and other.contains(space.id) and (!space.contains(other.id) or other_index < index)) break false;
            } else true;
        }
        piece.value = .{ .spaces = spaces.items };
        return piece;
    }

    fn snapshotRooms(self: *Worker, io: std.Io) !Rooms {
        return self.snapshotRoomsAt(@intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds())));
    }

    /// Reads only the rooms again whose piece is gone.
    pub fn snapshotRoomsAt(self: *Worker, now_ms: u64) !Rooms {
        const client = &self.client.?;
        const store = &client.store;
        const pieces = &self.pieces;
        var result: Rooms = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();
        var list: std.ArrayList(Room) = .empty;
        var invites: std.ArrayList(Invite) = .empty;
        var account: AccountRules = .{};
        defer account.arena.deinit();
        var has_account = false;
        result.ignored = try Ignored.list(a, store);
        result.packs = try Emotes.everywhere(a, store);
        result.recent_emoji = try RecentEmoji.list(a, store);
        result.sections = try ElementSections.list(a, store);
        try pieces.rooms.appendNTimes(gpa, .{}, store.rooms.count() - pieces.rooms.items.len);
        // One more for the Spaces.
        try result.pieces.ensureTotalCapacityPrecise(a, store.rooms.count() + 1);
        try list.ensureTotalCapacityPrecise(a, store.rooms.count());
        for (store.rooms.keys(), store.rooms.values(), pieces.rooms.items) |room_id, *stored, *known| {
            if (stored.membership == .invite) {
                const found = try invite(a, stored, try a.dupe(u8, room_id), client.session.user_id);
                if (!Ignored.has(result.ignored, found.inviter orelse "")) try invites.append(a, found);
            }
            if (stored.membership != .join) continue;
            if (known.room) |piece| if (isTimed(piece, stored)) pieces.dropRoom(known);
            const piece = known.room orelse piece: {
                if (!has_account) try account.read(store);
                has_account = true;
                if (known.members == null) known.members = try buildMembers(stored);
                const piece = try buildRoom(room_id, stored, known.members.?, &account, client.session, now_ms);
                if (piece.value.room.is_space) Pieces.drop(&pieces.spaces);
                known.room = piece;
                break :piece piece;
            };
            result.pieces.appendAssumeCapacity(piece.hold());
            if (!piece.value.room.is_space) list.appendAssumeCapacity(piece.value.room.room);
        }
        if (pieces.spaces == null) pieces.spaces = try buildSpaces(client, pieces.rooms.items);
        result.pieces.appendAssumeCapacity(pieces.spaces.?.hold());
        std.mem.sort(Room, list.items, {}, struct {
            fn less(_: void, x: Room, y: Room) bool {
                return std.ascii.lessThanIgnoreCase(x.title, y.title);
            }
        }.less);
        result.items = list.items;
        result.invites = invites.items;
        result.spaces = pieces.spaces.?.value.spaces;
        if (self.moderation_focus) |*focus| {
            result.moderation = try Moderation.snapshot(a, store, client.session.user_id, focus.request.focus_moderation);
            result.moderation_focus_id = focus.id;
        }
        return result;
    }

    pub fn dropClient(self: *Worker) void {
        self.pieces.deinit();
        if (self.client) |*client| client.deinit();
        self.client = null;
        self.sliding.resetWindow();
    }

    fn invalidate(self: *Worker, io: std.Io, ctx: *const WorkContext, reason: Text, save_status: SaveStatus) WorkResult {
        self.dropClient();
        if (ctx.remembered) session_mod.forget(ctx.store, io, gpa, ctx.session) catch {};
        return .{ .kind = .{ .session_invalid = reason }, .save_status = save_status };
    }

    const ApplyOutcome = struct {
        changed: bool = false,
        storage_failed: bool = false,
    };

    fn markAllCommandsFailed(commands: []PendingCommand) void {
        for (commands) |*cmd| {
            if (cmd.* == .enqueue) cmd.enqueue.status = .failed;
        }
    }

    /// Shows other clients the Markdown as HTML, and notifies the users in the text.
    fn composeText(a: std.mem.Allocator, room_id: Text, transaction_id: Text, body: Text, style: TextStyle) !matrix.send.TextMessage {
        var document = try Markdown.parse(a, body);
        document.user_ids = try Action.Relations.without(a, &.{ document.user_ids, style.mentions }, &.{});
        var html = style.html orelse try Markdown.html(a, document, body);
        // Other clients put the name before it, on the same line.
        if (style.html == null and style.msgtype == .emote and document.blocks.len == 1 and document.blocks[0].kind == .text) {
            if (html) |paragraph| html = paragraph["<p>".len .. paragraph.len - "</p>".len];
        }
        return .{
            .room_id = room_id,
            .transaction_id = transaction_id,
            .msgtype = style.msgtype,
            .body = body,
            .formatted_body = html,
            .mentions = .{ .user_ids = document.user_ids, .room = document.room },
        };
    }

    fn composeQueued(a: std.mem.Allocator, transaction_id: Text, queued: *const @FieldType(PendingCommand, "enqueue")) !matrix.send.TextMessage {
        var mentions: std.ArrayList(Text) = .empty;
        var ids = std.mem.tokenizeScalar(u8, queued.mentions, ' ');
        while (ids.next()) |id| try mentions.append(a, id);
        return composeText(a, queued.room_id, transaction_id, queued.body, .{ .msgtype = queued.msgtype, .html = queued.html, .mentions = mentions.items });
    }

    fn applyCommands(io: std.Io, db: *Store, commands: []PendingCommand) ApplyOutcome {
        var changed = false;
        var storage_failed = false;

        for (commands, 0..) |*cmd, idx| {
            switch (cmd.*) {
                .enqueue => |*e| {
                    const txn_id = e.transaction_id orelse matrix.send.newTransactionId(io);
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const composed = composeQueued(arena.allocator(), &txn_id, e) catch {
                        e.status = .failed;
                        continue;
                    };
                    _ = db.enqueueOutbox(composed) catch |err| switch (err) {
                        error.DuplicateTransactionId, error.InvalidMessage => {
                            e.status = .failed;
                            continue;
                        },
                        else => {
                            storage_failed = true;
                            markAllCommandsFailed(commands[idx..]);
                            break;
                        },
                    };
                    e.status = .acked;
                    changed = true;
                },
                .dismiss => |txn| {
                    const deleted = db.deleteOutbox(txn) catch {
                        storage_failed = true;
                        markAllCommandsFailed(commands[idx + 1 ..]);
                        break;
                    };
                    if (deleted) changed = true;
                },
            }
        }
        return .{
            .changed = changed,
            .storage_failed = storage_failed,
        };
    }

    /// Removes what `Store.save` and `Store.fillGap` leave. They remove an entry together with its echo,
    /// so an echo with a transaction ID is only saved beside its entry if an early version crashed right
    /// after it saved a sync. This runs before the next one is saved, so that echo is in the newest page.
    /// An echo without the ID can be anywhere, if it came before the answer to the send request did.
    fn reconcileOutboxForRoom(io: std.Io, db: *Store, room_id: Text, entries: []const matrix.Outbox.Entry) !bool {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Not in `seen_events` yet.
        var sent_events: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |entry| {
            if (entry.event_id) |id| if (std.mem.eql(u8, entry.room_id, room_id)) try sent_events.put(a, id, {});
        }
        var seen_events: std.StringHashMapUnmanaged(void) = .empty;
        var seen_txns: std.StringHashMapUnmanaged(void) = .empty;
        var before: ?i64 = null;
        while (true) {
            try io.checkCancel();
            var rows = try db.timeline(gpa, room_id, before, 50);
            defer rows.deinit();
            for (rows.items) |row| {
                if (sent_events.fetchRemove(row.event_id)) |sent| try seen_events.put(a, sent.key, {});
                if (before == null) if (try unsignedTransactionId(a, row.event.bytes)) |txn| {
                    try seen_txns.put(a, txn, {});
                };
            }
            if (sent_events.count() == 0 or rows.items.len < 50) break;
            before = rows.items[rows.items.len - 1].position;
        }
        var deleted = false;
        for (entries) |entry| {
            try io.checkCancel();
            if (!std.mem.eql(u8, entry.room_id, room_id)) continue;
            const matched_txn = seen_txns.contains(entry.transaction_id);
            const matched_event = if (entry.event_id) |eid| seen_events.contains(eid) else false;
            if (matched_txn or matched_event) {
                if (try db.deleteOutbox(entry.transaction_id)) deleted = true;
            }
        }
        return deleted;
    }

    fn reconcileAllOutbox(io: std.Io, db: *Store) !bool {
        var all = try db.outbox(gpa);
        defer all.deinit();
        if (all.items.len == 0) return false;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var checked: std.StringHashMapUnmanaged(void) = .empty;
        var deleted = false;
        for (all.items) |entry| {
            try io.checkCancel();
            if (checked.contains(entry.room_id)) continue;
            try checked.put(a, entry.room_id, {});
            if (try reconcileOutboxForRoom(io, db, entry.room_id, all.items)) deleted = true;
        }
        return deleted;
    }

    /// Refreshes the token once. Returns the result that ends the step if that failed.
    fn refreshSession(self: *Worker, io: std.Io, ctx: *const WorkContext, save_status: *SaveStatus) ?WorkResult {
        const refreshed = session_mod.refreshAndSave(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered, ctx.oauth) catch return self.goOffline(save_status.*);
        switch (refreshed) {
            .refreshed => |r| {
                save_status.* = if (r.save_failed) .failed else .saved;
                self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
                return null;
            },
            .offline => |retry_after_ms| {
                var stopped = self.goOffline(save_status.*);
                stopped.kind.offline.retry_after_ms = retry_after_ms;
                return stopped;
            },
            .invalid => return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status.*),
        }
    }

    /// Asks the server whose session this is. Returns the result that ends the step unless it is the expected one.
    fn verifySession(self: *Worker, io: std.Io, ctx: *const WorkContext, save_status: *SaveStatus) ?WorkResult {
        const verified = session_mod.verify(&self.http.?, io, gpa, ctx.session, ctx.store, ctx.remembered, ctx.oauth) catch return self.goOffline(save_status.*);
        switch (verified) {
            .invalid => |reason| return self.invalidate(io, ctx, reason, save_status.*),
            inline .verified, .offline => |v| if (v.rotated) {
                save_status.* = if (v.save_failed) .failed else .saved;
                self.token_expires_at = session_mod.nextRefreshDeadline(io, ctx.session.expires_in_ms);
            },
        }
        if (verified != .offline) return null;
        var stopped = self.goOffline(save_status.*);
        stopped.kind.offline.retry_after_ms = verified.offline.retry_after_ms;
        return stopped;
    }

    /// Without the cache.
    fn verifyOnly(self: *Worker, io: std.Io, ctx: *const WorkContext) WorkResult {
        if (self.http == null) self.http = matrix.HttpClient.init(gpa, io);
        var save_status: SaveStatus = .unchanged;
        return self.verifySession(io, ctx, &save_status) orelse .{ .kind = .storage_failed, .save_status = save_status, .verified = true };
    }

    fn goOffline(self: *Worker, save_status: SaveStatus) WorkResult {
        self.dropClient();
        return .{ .kind = .{ .offline = .{} }, .save_status = save_status };
    }

    /// Encrypts the message if the room is encrypted. Never sends it in plaintext then.
    fn sendEntry(self: *Worker, io: std.Io, ctx: *const WorkContext, entry: matrix.Outbox.Entry) !Crypto.SendResult {
        const client = &self.client.?;
        const room = client.store.rooms.getPtr(entry.room_id);
        if (!Crypto.enabled or room == null or !Crypto.isEncrypted(room.?)) {
            var out = try client.sendText(gpa, entry.textMessage(), .{});
            const reason = switch (out) {
                .sent => |sent| return .{ .sent = sent.event_id },
                .failed => |reason| reason,
            };
            defer out.deinit(gpa);
            if (!Crypto.enabled or reason != .encrypted_room) {
                var failure: Action.Failure = .from(reason, io);
                failure.refreshable = session_mod.canRefreshSendFailure(reason);
                failure.session_ended = session_mod.isInvalidSessionSendFailure(reason);
                failure.retryable = matrix.Outbox.classifyFailure(reason) == .retryable;
                failure.retry_after_ms = Crypto.retryDelay(matrix.Outbox, reason, io) orelse 0;
                return .{ .failed = failure };
            }
        }
        return self.crypto.sendEntry(io, &self.http.?, ctx.session, entry);
    }

    fn flushOutbox(self: *Worker, io: std.Io, db: *Store, ctx: *WorkContext, save_status: *SaveStatus) ?WorkResult {
        var outbox_changed = false;
        var waiting: ?Action.Failure = null;
        var pending = db.pendingOutbox(gpa) catch return .{ .kind = .storage_failed, .save_status = save_status.* };
        defer pending.deinit();
        for (pending.items) |entry| {
            var retried_after_refresh = false;
            while (true) {
                const result = self.sendEntry(io, ctx, entry) catch {
                    self.dropClient();
                    return .{ .kind = .{ .offline = .{ .outbox_changed = outbox_changed } }, .save_status = save_status.* };
                };
                switch (result) {
                    .sent => |event_id| {
                        defer gpa.free(event_id);
                        db.markOutboxSent(entry.transaction_id, event_id) catch |err| switch (err) {
                            error.UnknownTransactionId, error.InvalidTransition, error.InvalidEventId => {},
                            else => return .{ .kind = .storage_failed, .save_status = save_status.* },
                        };
                        outbox_changed = true;
                        break;
                    },
                    .unavailable => {
                        waiting = .{ .kind = .crypto_unavailable, .retryable = true };
                        break;
                    },
                    .failed => |failure| {
                        if (!retried_after_refresh and failure.refreshable and ctx.session.refresh_token != null) {
                            retried_after_refresh = true;
                            var stopped = self.refreshSession(io, ctx, save_status) orelse continue;
                            if (stopped.kind == .offline) stopped.kind.offline.outbox_changed = outbox_changed;
                            return stopped;
                        }
                        if (failure.session_ended) {
                            return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status.*);
                        }
                        if (!failure.retryable) {
                            db.markOutboxFailed(entry.transaction_id) catch |err| switch (err) {
                                error.UnknownTransactionId, error.InvalidTransition => {},
                                else => return .{ .kind = .storage_failed, .save_status = save_status.* },
                            };
                            outbox_changed = true;
                            break;
                        }
                        if (failure.retry_after_ms == null) {
                            waiting = failure;
                            break;
                        }
                        ctx.outbox_report = .{ .finished = failure };
                        self.dropClient();
                        return .{ .kind = .{ .offline = .{ .outbox_changed = outbox_changed, .retry_after_ms = failure.retry_after_ms.? } }, .save_status = save_status.* };
                    },
                }
            }
        }
        ctx.outbox_report = .{ .finished = waiting };
        if (!outbox_changed) return null;
        const rooms = self.snapshotRooms(io) catch return .{ .kind = .storage_failed, .save_status = save_status.* };
        return .{
            .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = true, .outbox_changed = true } },
            .save_status = save_status.*,
            .outbox_dirty_update = .clear,
        };
    }

    /// Returns a result only if the session or the connection is lost.
    fn flushCrypto(self: *Worker, io: std.Io, key: CacheKey, ctx: *const WorkContext, save_status: *SaveStatus) ?WorkResult {
        if (!self.crypto.wantsFlush(io)) return null;
        for (0..2) |attempt| {
            const failure = self.crypto.flush(io, &self.http.?, ctx.session) catch return self.goOffline(save_status.*);
            const reason = failure orelse {
                if (!self.crypto.hasStaleDeviceLists()) key.clearDeviceRefresh(io);
                return null;
            };
            if (attempt == 0 and reason.refreshable and ctx.session.refresh_token != null) {
                if (self.refreshSession(io, ctx, save_status)) |stopped| return stopped;
                continue;
            }
            if (reason.session_ended) return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status.*);
            return null;
        }
        return null;
    }

    fn runAction(self: *Worker, io: std.Io, ctx: *const WorkContext, db: *Store, action: *Action) !Action.Outcome {
        const a = action.arena.allocator();
        const http = &self.http.?;
        if (action.request == .send_media) return self.sendMediaEvent(io, a, ctx, action.request.send_media);
        switch (action.request) {
            .send_relation => |*request| {
                if (request.kind == .position) if (try Locations.refusal(io, a, http, ctx.session, &self.client.?.store, request.room_id, request.kind.position.share, null)) |failure| return .{ .failed = failure };
                return self.sendRelation(io, a, ctx, request);
            },
            .redact_event => |*request| return self.redactEvent(io, a, ctx, request),
            .start_live_location => |*request| {
                if (try Locations.start(io, a, http, ctx.session, &self.client.?.store, request)) |failure| return .{ .failed = failure };
                var first: Action.SendRelation = .{
                    .room_id = request.room_id,
                    .kind = .{ .position = .{ .share = request.started.?.share, .point = request.point, .ts = request.ts } },
                    .transaction_id = request.transaction_id,
                };
                return self.sendRelation(io, a, ctx, &first);
            },
            .stop_live_location => |request| return Locations.stop(io, a, http, ctx.session, &self.client.?.store, request.room_id),
            .send_call => |*request| return CallSignaling.send(io, a, &self.client.?, &self.crypto, http, ctx.session, request),
            .get_turn => return CallSignaling.fetchTurn(io, a, http, ctx.session),
            .rtc_task => |task| return .{ .rtc = try Rtc.perform(io, http, gpa, ctx.session, .public, task.job) },
            .set_room_notifications => |r| return PushRules.set(io, a, http, ctx.session, &self.client.?.store, r.room_id, r.mode),
            .focus_moderation => |focus| return self.focusModeration(action.id, focus),
            .count_messages => |request| return Moderation.countMessages(io, db, request),
            .event_source => |r| return EventSource.load(io, a, &self.crypto, db, r.room_id, r.event_id, r.position),
            .change_pack => |change| return PackChange.run(io, a, http, ctx.session, change, null),
            .set_pack_global => |g| return PackChange.setGlobal(io, a, http, ctx.session, g.room_id, g.state_key, g.enabled),
            .use_emoji => |key| return RecentEmoji.use(io, a, http, ctx.session, key),
            .set_ignored_user => |change| return Ignored.set(io, a, http, ctx.session, change),
            .search_server => |request| return Search.server(io, a, http, ctx.session, &self.client.?.store, request),
            .search_history => |request| return Search.history(io, a, &self.crypto, db, request),
            else => {},
        }
        if (try Moderation.run(io, a, http, ctx.session, &self.client.?.store, action.request)) |outcome| return outcome;
        if (try Direct.run(io, a, http, ctx.session, action.request)) |outcome| return outcome;
        if (try RoomActions.run(io, a, http, ctx.session, db, action.request)) |outcome| return outcome;
        if (try Devices.run(io, a, http, ctx.session, &action.request)) |outcome| return outcome;
        if (try Account.run(io, a, http, ctx.session, &action.request)) |outcome| return outcome;
        if (try Presence.run(io, a, http, ctx.session, action.request)) |outcome| return outcome;
        return self.crypto.run(.{ .io = io, .a = a, .http = http, .session = ctx.session, .rooms = &self.client.?.store }, action.request);
    }

    fn sendMediaEvent(self: *Worker, io: std.Io, a: std.mem.Allocator, ctx: *const WorkContext, media: Action.SendMedia) !Action.Outcome {
        const content = media.uploaded.?;
        if (media.waveform) |*heights| return self.sendMessageEvent(io, a, ctx, media, "m.room.message", try voiceContent(a, content, heights));
        if (media.sticker != null) return self.sendMessageEvent(io, a, ctx, media, "m.sticker", try stickerContent(a, content));
        if (media.caption) |caption| if (try captionContent(a, content, caption, media.mentions, ctx.session.user_id)) |json| return self.sendMessageEvent(io, a, ctx, media, "m.room.message", json);
        if (content.source == .encrypted) switch (try self.crypto.sendMedia(io, &self.http.?, ctx.session, media.room_id, &media.transaction_id, content)) {
            .sent => |event_id| {
                defer gpa.free(event_id);
                return .{ .sent = .{ .event_id = try a.dupe(u8, event_id) } };
            },
            .failed => |failure| return .{ .failed = failure },
            .unavailable => return .{ .failed = .{ .kind = .crypto_unavailable, .retryable = true } },
        };
        // Refused by the SDK if the room became encrypted since the upload.
        return switch (try self.client.?.sendMedia(a, .{ .room_id = media.room_id, .transaction_id = &media.transaction_id, .content = content }, .{})) {
            .sent => |sent| .{ .sent = .{ .event_id = sent.event_id } },
            .failed => |reason| .{ .failed = .from(reason, io) },
        };
    }

    /// Like `sendMediaEvent`, for content that the SDK has no type for.
    fn sendMessageEvent(self: *Worker, io: std.Io, a: std.mem.Allocator, ctx: *const WorkContext, media: Action.SendMedia, event_type: Text, content: Text) !Action.Outcome {
        // What has the key of an encrypted file must never go out as it is.
        if (media.uploaded.?.source == .encrypted) return switch (try self.crypto.sendEvent(io, &self.http.?, ctx.session, media.room_id, &media.transaction_id, event_type, content)) {
            .sent => |event_id| {
                defer gpa.free(event_id);
                return .{ .sent = .{ .event_id = try a.dupe(u8, event_id) } };
            },
            .failed => |failure| .{ .failed = failure },
            .unavailable => .{ .failed = .{ .kind = .crypto_unavailable, .retryable = true } },
        };
        // Refused by the SDK if the room became encrypted since the upload.
        return switch (try self.client.?.sendEvent(a, .{ .room_id = media.room_id, .transaction_id = &media.transaction_id, .event_type = event_type, .content_json = content }, .{})) {
            .sent => |sent| .{ .sent = .{ .event_id = sent.event_id } },
            .failed => |reason| .{ .failed = .from(reason, io) },
        };
    }

    /// Like the content of a picture, but the type of the event says what it is.
    fn stickerContent(a: std.mem.Allocator, content: matrix.media_events.MediaContent) !Text {
        const plain = try matrix.media_events.toJsonAlloc(a, content);
        return std.mem.concat(a, u8, &.{ "{", std.mem.cutPrefix(u8, plain, "{\"msgtype\":\"m.image\",") orelse return error.InvalidMediaEvent });
    }

    /// The content of a file whose caption mentions someone, or null.
    fn captionContent(a: std.mem.Allocator, content: matrix.media_events.MediaContent, caption: Text, mentions: []const Text, me: Text) !?Text {
        const document = try Markdown.parse(a, caption);
        const user_ids = try Action.Relations.without(a, &.{ document.user_ids, mentions }, &.{me});
        if (user_ids.len == 0 and !document.room) return null;
        const plain = try matrix.media_events.toJsonAlloc(a, content);
        const html = try Markdown.html(a, document, caption);
        const added = try std.json.Stringify.valueAlloc(a, .{
            .format = if (html == null) null else @as(?Text, "org.matrix.custom.html"),
            .formatted_body = html,
            .@"m.mentions" = matrix.send.Mentions{ .user_ids = user_ids, .room = document.room },
        }, .{ .emit_null_optional_fields = false });
        return try std.mem.concat(a, u8, &.{ plain[0 .. plain.len - 1], ",", added[1..] });
    }

    /// Marks the sound as a voice message (MSC3245), with its waveform (MSC1767 and MSC3246).
    fn voiceContent(a: std.mem.Allocator, content: matrix.media_events.MediaContent, heights: []const u16) !Text {
        const plain = try matrix.media_events.toJsonAlloc(a, content);
        return std.fmt.allocPrint(a,
            \\{s},"org.matrix.msc1767.audio":{{"duration":{d},"waveform":{f}}},"org.matrix.msc3245.voice":{{}}}}
        , .{ plain[0 .. plain.len - 1], content.info.?.duration.?, std.json.fmt(heights, .{}) });
    }

    /// Encrypts the event if the room is encrypted. Never sends it in plaintext then.
    fn sendRelation(self: *Worker, io: std.Io, a: std.mem.Allocator, ctx: *const WorkContext, request: *Action.SendRelation) !Action.Outcome {
        if (request.transaction_id == null) request.transaction_id = matrix.send.newTransactionId(io);
        const transaction_id: Text = &request.transaction_id.?;
        const event_type = request.kind.eventType();
        const content = try Action.Relations.content(a, request.kind, request.body, request.html, request.mentions, ctx.session.user_id);
        const client = &self.client.?;
        const room = client.store.rooms.getPtr(request.room_id);
        if (!Crypto.enabled or room == null or !Crypto.isEncrypted(room.?)) {
            var out = try client.sendEvent(a, .{ .room_id = request.room_id, .transaction_id = transaction_id, .event_type = event_type, .content_json = content }, .{});
            switch (out) {
                .sent => |sent| return .{ .sent = .{ .event_id = sent.event_id } },
                .failed => |reason| {
                    // The room became encrypted, and the store does not know it yet.
                    if (!Crypto.enabled or reason != .encrypted_room) return .{ .failed = .from(reason, io) };
                    out.deinit(a);
                },
            }
        }
        return switch (try self.crypto.sendEvent(io, &self.http.?, ctx.session, request.room_id, transaction_id, event_type, content)) {
            .sent => |event_id| {
                defer gpa.free(event_id);
                return .{ .sent = .{ .event_id = try a.dupe(u8, event_id) } };
            },
            .failed => |failure| .{ .failed = failure },
            .unavailable => .{ .failed = .{ .kind = .crypto_unavailable, .retryable = true } },
        };
    }

    /// A redaction is never encrypted, so it is the same in both kinds of room.
    fn redactEvent(self: *Worker, io: std.Io, a: std.mem.Allocator, ctx: *const WorkContext, request: *Action.RedactEvent) !Action.Outcome {
        if (request.transaction_id == null) request.transaction_id = matrix.send.newTransactionId(io);
        return switch (try matrix.rooms.redact(&self.http.?, a, ctx.session, .{
            .room_id = request.room_id,
            .event_id = request.event_id,
            .transaction_id = &request.transaction_id.?,
        }, .{})) {
            .sent => |sent| .{ .sent = .{ .event_id = sent.event_id } },
            .failed => |reason| .{ .failed = .from(reason, io) },
        };
    }

    /// Gives every action an outcome. Returns a result only if the step cannot go on.
    fn runActions(self: *Worker, io: std.Io, ctx: *WorkContext, db: *Store, save_status: *SaveStatus) ?WorkResult {
        var refreshed = false;
        for (ctx.actions.items) |*action| {
            while (true) {
                const outcome: Action.Outcome = self.runAction(io, ctx, db, action) catch |err| .{ .failed = .fromError(err) };
                action.outcome = outcome;
                // Nothing may use the session anymore, or it would look like one that expired.
                if (outcome == .deactivated) return self.invalidate(io, ctx, Account.farewell(outcome.deactivated), save_status.*);
                if (outcome != .failed) break;
                // A step is canceled only to shut down.
                if (outcome.failed.kind == .canceled) return self.goOffline(save_status.*);
                if (outcome.failed.refreshable and !refreshed and ctx.session.refresh_token != null) {
                    refreshed = true;
                    if (self.refreshSession(io, ctx, save_status)) |stopped| return stopped;
                    continue;
                }
                if (outcome.failed.session_ended) return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status.*);
                break;
            }
        }
        return null;
    }

    fn runLocalActions(self: *Worker, io: std.Io, ctx: *WorkContext, db: *Store) void {
        for (ctx.actions.items) |*action| {
            if (!action.request.isLocal()) {
                action.fail(.offline);
                continue;
            }
            if (action.request == .focus_moderation) {
                action.outcome = self.focusModeration(action.id, action.request.focus_moderation) catch |err| .{ .failed = .fromError(err) };
                continue;
            }
            if (action.request == .count_messages) {
                action.outcome = Moderation.countMessages(io, db, action.request.count_messages) catch |err| .{ .failed = .fromError(err) };
                continue;
            }
            if (action.request == .event_source) {
                const r = action.request.event_source;
                action.outcome = EventSource.load(io, action.arena.allocator(), &self.crypto, db, r.room_id, r.event_id, r.position) catch |err| .{ .failed = .fromError(err) };
                continue;
            }
            if (action.request == .search_history) {
                action.outcome = Search.history(io, action.arena.allocator(), &self.crypto, db, action.request.search_history) catch |err| .{ .failed = .fromError(err) };
                continue;
            }
            action.outcome = self.crypto.run(.{
                .io = io,
                .a = action.arena.allocator(),
                .http = null,
                .session = ctx.session,
                .rooms = &self.client.?.store,
            }, action.request) catch |err| .{ .failed = .fromError(err) };
        }
    }

    fn workStep(self: *Worker, io: std.Io, ctx: *WorkContext) WorkResult {
        // First, as the store has the batch already, however this step ends.
        if (ctx.sync_update) |*update| if (self.client) |*client| self.pieces.forget(&client.store, update.changes);
        var save_status: SaveStatus = .unchanged;
        var outbox_dirty_update: FlagUpdate = .unchanged;
        var reconcile_needed_update: FlagUpdate = .unchanged;
        if (ctx.retry_token_save and ctx.remembered) {
            if (session_mod.saveRotated(ctx.store, io, gpa, ctx.session)) |_| {
                save_status = .saved;
            } else |_| {
                save_status = .failed;
            }
        }

        const key = CacheKey.fromSession(ctx.root, ctx.session) catch {
            // Drop any advanced in-memory sync client if an unsaved batch could not be committed.
            if (ctx.sync_update != null) self.dropClient();
            markAllCommandsFailed(ctx.commands.items);
            return .{ .kind = .storage_failed, .save_status = save_status };
        };
        var db = key.open(io) catch {
            if (ctx.sync_update != null) self.dropClient();
            markAllCommandsFailed(ctx.commands.items);
            return .{ .kind = .storage_failed, .save_status = save_status };
        };
        defer db.close();

        var outbox_changed = false;
        if (ctx.commands.items.len > 0) {
            const outcome = applyCommands(io, &db, ctx.commands.items);
            outbox_changed = outcome.changed;
            if (outcome.changed) outbox_dirty_update = .set;
            if (outcome.storage_failed) {
                if (ctx.sync_update != null) self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                };
            }
        }

        if (self.http == null) self.http = matrix.HttpClient.init(gpa, io);
        var is_new_client = false;
        if (self.client == null) {
            const saved = db.load(gpa) catch {
                if (ctx.sync_update != null) self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                };
            };
            self.client = matrix.SyncClient.init(gpa, &self.http.?, ctx.session);
            self.client.?.store = saved;
            const need_device_refresh = (self.client.?.store.next_batch != null and matrix.sliding_sync.isCheckpoint(self.client.?.store.next_batch.?)) or
                (Crypto.enabled and key.hasDeviceRefresh(io));
            if (need_device_refresh) {
                // Restarting from an MSC4186 checkpoint (or with an uncompleted refresh marker)
                // omits historical device-list deltas; invalidate tracked users before encrypted sends run.
                self.crypto.requireTrackedUsersRefresh(io);
            }
            is_new_client = true;
        }
        self.crypto.open(io, .{
            .key = key,
            .session = ctx.session,
            .secrets = ctx.store,
            .remembered = ctx.remembered,
            .db = &db,
            .rooms = &self.client.?.store,
        });
        if (ctx.local_only) self.runLocalActions(io, ctx, &db);
        if (is_new_client) {
            if (ctx.local_only or ctx.cache_only or !self.loaded) {
                const rooms = self.snapshotRooms(io) catch {
                    if (ctx.sync_update != null) self.dropClient();
                    return .{
                        .kind = .storage_failed,
                        .save_status = save_status,
                        .outbox_dirty_update = outbox_dirty_update,
                        .reconcile_needed_update = reconcile_needed_update,
                    };
                };
                return .{
                    .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify, .outbox_changed = outbox_changed } },
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                    .reconcile_needed_update = reconcile_needed_update,
                };
            }
        }
        // Run full outbox recovery only in non-local work steps so `local_only` stays bounded
        // and `deinit()` cancels between pages via `io.checkCancel()`.
        if (!ctx.local_only and ctx.reconcile_needed and ctx.sync_update == null) {
            if (reconcileAllOutbox(io, &db)) |deleted| {
                if (deleted) outbox_changed = true;
                reconcile_needed_update = .clear;
            } else |_| {
                reconcile_needed_update = .set;
            }
        }

        if (ctx.sync_update) |*update| {
            const typing_updates = extractTypingUpdates(update, ctx.session.user_id);
            // Persist the device-list refresh obligation BEFORE committing the replacement
            // checkpoint so a crash or locked crypto store across a `/v3/sync` fallback never
            // loses the obligation to re-query tracked users' devices.
            if (ctx.connection_reset and Crypto.enabled) {
                key.markDeviceRefresh(io) catch {
                    var owned_tu = typing_updates;
                    for (owned_tu.items) |*tu| tu.deinit();
                    owned_tu.deinit(gpa);
                    self.dropClient();
                    return .{
                        .kind = .storage_failed,
                        .save_status = save_status,
                        .outbox_dirty_update = outbox_dirty_update,
                    };
                };
            }
            // Also removes the outbox entries whose events came back, in the same transaction.
            self.crypto.commit(io, &db, update, &self.client.?.store) catch {
                var owned_tu = typing_updates;
                for (owned_tu.items) |*tu| tu.deinit();
                owned_tu.deinit(gpa);
                self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                };
            };
            if (ctx.connection_reset) self.crypto.requireTrackedUsersRefresh(io);
            // Restrict notifications and call signals to each room's live suffix so progressive
            // window expansion does not notify about historical messages (already committed above).
            var live_rooms_buf: ?[]matrix.SyncStore.RoomChange = null;
            defer if (live_rooms_buf) |buf| gpa.free(buf);
            var live_update = update.*;
            if (!ctx.suppress_notifications and ctx.live_rooms.len > 0) {
                if (gpa.alloc(matrix.SyncStore.RoomChange, update.changes.rooms.len)) |buf| {
                    live_rooms_buf = buf;
                    for (update.changes.rooms, buf) |change, *dst| {
                        dst.* = change;
                        const suffix = SlidingSync.liveSuffixLen(change.timeline.len, ctx.live_rooms, change.room_id);
                        dst.timeline = change.timeline[change.timeline.len - suffix ..];
                    }
                    live_update.changes.rooms = buf;
                } else |_| {
                    live_update.changes.rooms = &.{};
                }
            }
            // An initial sync (or initial `/v3/sync` fallback) only holds history. A call that is
            // lost for want of memory rings again on no device, so the caller hears that nobody answers.
            const collect_live = self.notify_armed and update.changes.since != null and !ctx.suppress_notifications;
            var call_events: CallSignaling.Batch = if (collect_live)
                CallSignaling.collect(io, &live_update, &self.client.?.store, &self.crypto, ctx.session.user_id) catch .{}
            else
                .{};
            const notices: Notices.List = if (collect_live)
                Notices.collect(io, &live_update, &self.client.?.store, &self.crypto, ctx.session.user_id) catch .empty
            else
                .empty;
            self.notify_armed = true;
            const rooms = self.snapshotRooms(io) catch {
                var owned_tu = typing_updates;
                for (owned_tu.items) |*tu| tu.deinit();
                owned_tu.deinit(gpa);
                var owned_notices = notices;
                Notices.free(&owned_notices);
                call_events.deinit();
                self.dropClient();
                return .{
                    .kind = .storage_failed,
                    .save_status = save_status,
                    .outbox_dirty_update = outbox_dirty_update,
                    .reconcile_needed_update = reconcile_needed_update,
                };
            };
            return .{
                .kind = .{ .rooms = .{ .snapshot = rooms, .synced = true, .verified = true, .outbox_changed = outbox_changed } },
                .save_status = save_status,
                .outbox_dirty_update = outbox_dirty_update,
                .reconcile_needed_update = reconcile_needed_update,
                .typing_updates = typing_updates,
                .receipts = .collect(update, ctx.session.user_id),
                .presence = .collect(update, std.Io.Clock.real.now(io).toMilliseconds()),
                .notices = notices,
                .calls = call_events,
            };
        }

        if (ctx.local_only or ctx.cache_only or ctx.commands.items.len > 0) {
            const rooms = self.snapshotRooms(io) catch return .{
                .kind = .storage_failed,
                .save_status = save_status,
                .outbox_dirty_update = outbox_dirty_update,
                .reconcile_needed_update = reconcile_needed_update,
            };
            return .{
                .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = !ctx.need_verify, .outbox_changed = outbox_changed } },
                .save_status = save_status,
                .outbox_dirty_update = outbox_dirty_update,
                .reconcile_needed_update = reconcile_needed_update,
            };
        }

        if (ctx.sync_failure) |reason| {
            if (!ctx.sync_retried_after_refresh and session_mod.canRefreshAfter(reason) and ctx.session.refresh_token != null) {
                var result = self.refreshSession(io, ctx, &save_status) orelse WorkResult{ .kind = .retry_sync, .save_status = save_status };
                result.reconcile_needed_update = reconcile_needed_update;
                return result;
            }
            if (session_mod.classifySyncFailure(reason) == .invalid_session) {
                return self.invalidate(io, ctx, session_mod.invalid_session_message, save_status);
            }
            self.dropClient();
            return .{ .kind = .{ .offline = .{ .retry_after_ms = Action.Failure.from(reason, io).retry_after_ms orelse 0 } }, .save_status = save_status, .reconcile_needed_update = reconcile_needed_update };
        }

        // Refresh is serialized inside the work phase so it never overlaps `SyncClient.next` or `sendText`.
        var sliding_probe: ?SlidingSync.ProbeResult = null;
        const stopped = blk: {
            if (ctx.need_verify) if (self.verifySession(io, ctx, &save_status)) |result| break :blk result;
            if (ctx.probe_sliding) sliding_probe = SlidingSync.probe(&self.http.?, ctx.session);
            if (ctx.session.refresh_token != null and (ctx.refresh or session_mod.shouldRefreshProactively(io, self.token_expires_at))) {
                if (self.refreshSession(io, ctx, &save_status)) |result| break :blk result;
            }
            if (self.flushCrypto(io, key, ctx, &save_status)) |result| break :blk result;
            if (self.runActions(io, ctx, &db, &save_status)) |result| break :blk result;
            break :blk if (ctx.hold_outbox) null else self.flushOutbox(io, &db, ctx, &save_status);
        };
        if (stopped) |res| {
            var owned = res;
            owned.sliding_probe = sliding_probe;
            if (reconcile_needed_update != .unchanged) owned.reconcile_needed_update = reconcile_needed_update;
            return owned;
        }

        const rooms = self.snapshotRooms(io) catch return .{
            .kind = .storage_failed,
            .save_status = save_status,
            .reconcile_needed_update = reconcile_needed_update,
            .sliding_probe = sliding_probe,
        };
        return .{
            .kind = .{ .rooms = .{ .snapshot = rooms, .synced = false, .verified = true, .outbox_changed = outbox_changed } },
            .save_status = save_status,
            .outbox_dirty_update = .clear,
            .reconcile_needed_update = reconcile_needed_update,
            .sliding_probe = sliding_probe,
        };
    }

    pub fn freeCommandList(commands: *std.ArrayList(PendingCommand)) void {
        for (commands.items) |*cmd| cmd.deinit();
        commands.deinit(gpa);
        commands.* = .empty;
    }

    fn runWork(self: *Worker, io: std.Io, ctx_in: WorkContext) WorkResult {
        var ctx = ctx_in;
        defer {
            if (ctx.sync_update) |*u| u.deinit(gpa);
            SlidingSync.freeLiveRooms(ctx.live_rooms);
            if (ctx.sync_failure) |*f| f.deinit();
            self.done.store(true, .release);
            self.wake.call();
        }
        var result = if (ctx.verify_only) self.verifyOnly(io, &ctx) else self.workStep(io, &ctx);
        // Transfer the processed command list back with zero allocation so no receipt can be lost on OOM.
        result.completed_commands = ctx.commands;
        ctx.commands = .empty;
        for (ctx.actions.items) |*action| {
            if (action.outcome == null) action.fail(switch (result.kind) {
                .offline => .offline,
                .storage_failed => .storage,
                .session_invalid => .unauthorized,
                .rooms, .retry_sync => .internal,
            });
            action.wipeSecrets();
        }
        result.completed_actions = ctx.actions;
        ctx.actions = .empty;
        result.outbox_report = ctx.outbox_report;
        var verifications: Verifications = .{};
        if (self.crypto.verifications(io, verifications.arena.allocator())) |items| {
            verifications.items = items;
            result.verifications = verifications;
        } else |_| verifications.deinit();
        return result;
    }

    fn copyLiveRooms(meta: []const matrix.SyncClient.RoomMeta) error{OutOfMemory}![]SlidingSync.LiveRoom {
        if (meta.len == 0) return &.{};
        const out = try gpa.alloc(SlidingSync.LiveRoom, meta.len);
        var count: usize = 0;
        errdefer {
            for (out[0..count]) |r| gpa.free(r.room_id);
            gpa.free(out);
        }
        for (meta) |room| {
            const rid = try gpa.dupe(u8, room.room_id);
            out[count] = .{ .room_id = rid, .num_live = room.num_live, .initial = room.initial };
            count += 1;
        }
        return out;
    }

    /// Runs ONLY `SyncClient.next` / `SyncClient.nextSliding`. Isolated from SQLite, `sendText`,
    /// and `refreshAndSave` so cancelling an idle long-poll can never interrupt writes or token rotation.
    ///
    /// Until the worker is `ready` (or while expanding a sliding window) the rest of the app waits
    /// for this sync, so a quiet account must not hold it at the server.
    fn runSyncPoll(
        self: *Worker,
        presence: ?Presence.State,
        ready: bool,
        sliding_mode: SlidingSync.Mode,
        windows: SlidingSync.Windows,
        expanding: bool,
        subscribed_room: ?[]u8,
    ) SyncPollResult {
        defer {
            if (subscribed_room) |room| gpa.free(room);
            self.done.store(true, .release);
            self.wake.call();
        }
        var fell_back_to_v3 = false;
        if (sliding_mode == .enabled) {
            const had_pos = self.client.?.sliding_pos != null;
            var ranges_buf: [3][1]matrix.sliding_sync.Range = undefined;
            const lists = SlidingSync.buildLists(windows, &ranges_buf);
            var sub_buf: [1]matrix.sliding_sync.RoomSubscription = undefined;
            const subs: []const matrix.sliding_sync.RoomSubscription = if (subscribed_room) |rid| blk: {
                sub_buf[0] = SlidingSync.buildSubscription(rid);
                break :blk &sub_buf;
            } else &.{};
            var opts: matrix.SyncClient.SlidingNextOptions = .{
                .conn_id = SlidingSync.conn_id,
                .lists = &lists,
                .room_subscriptions = subs,
                .extensions = SlidingSync.default_extensions,
            };
            if (!ready or expanding) {
                opts.timeout_ms = 0;
                opts.timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
            }
            const out = self.client.?.nextSliding(opts) catch |err| {
                return if (err == error.Canceled) .canceled else .transport_failed;
            };
            switch (out) {
                .updated => |sliding_upd| {
                    var owned = sliding_upd;
                    const totals: SlidingSync.ListTotals = .{
                        .rooms = owned.listCount("rooms"),
                        .spaces = owned.listCount("spaces"),
                        .invites = owned.listCount("invites"),
                    };
                    const connection_reset = owned.connection_reset;
                    var suppress_notifications = false;
                    const live_rooms: []SlidingSync.LiveRoom = copyLiveRooms(owned.rooms) catch blk: {
                        // OOM copying live-suffix metadata must suppress collectors rather than
                        // fall back to unfiltered timelines that could notify on history.
                        suppress_notifications = true;
                        break :blk &.{};
                    };
                    return .{ .updated = .{
                        .update = owned.intoUpdate(gpa),
                        .connection_reset = connection_reset,
                        .suppress_notifications = suppress_notifications,
                        .list_totals = totals,
                        .live_rooms = live_rooms,
                    } };
                },
                .failed => |reason| {
                    var owned = reason;
                    if (owned.isUnknownPos()) {
                        return .{ .sliding_reset = .{
                            .had_pos = had_pos,
                            .failure = owned.intoSyncFailure(),
                        } };
                    }
                    if (owned.isUnsupported()) {
                        owned.deinit();
                        fell_back_to_v3 = true;
                    } else {
                        return .{ .failed = owned.intoSyncFailure() };
                    }
                },
            }
        }
        const from_sliding_checkpoint = if (self.client.?.store.next_batch) |nb|
            matrix.sliding_sync.isCheckpoint(nb)
        else
            false;
        var options: matrix.SyncClient.NextOptions = .{ .set_presence = presence };
        if (!ready and self.client.?.store.next_batch != null) {
            options.timeout_ms = 0;
            // The default deadline shrinks with `timeout_ms`, but catching up can be a large download.
            options.timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
        }
        const out = self.client.?.next(options) catch |err| {
            return if (err == error.Canceled) .canceled else .transport_failed;
        };
        return switch (out) {
            .updated => |u| .{ .updated = .{
                .update = u,
                .connection_reset = fell_back_to_v3 or from_sliding_checkpoint,
                .suppress_notifications = fell_back_to_v3 or from_sliding_checkpoint,
                .fell_back_to_v3 = fell_back_to_v3,
            } },
            .failed => |f| .{ .failed = f },
        };
    }

    fn applySaveStatus(self: *Worker, status: SaveStatus, remembered: bool) void {
        switch (status) {
            .saved => {
                self.save_warning = false;
                self.pending_token_save = false;
            },
            .failed => {
                self.save_warning = true;
                if (remembered) self.pending_token_save = true;
            },
            .unchanged => {},
        }
    }

    fn applyWorkResult(self: *Worker, io: std.Io, result_in: WorkResult, remembered: bool, now_ms: i64) bool {
        var result = result_in;
        self.applySaveStatus(result.save_status, remembered);
        if (result.sliding_probe) |probe_res| self.sliding.applyProbe(probe_res, io);
        if (result.verified) self.verified = true;
        switch (result.reconcile_needed_update) {
            .set => self.reconcile_needed = true,
            .clear => self.reconcile_needed = false,
            .unchanged => {},
        }
        switch (result.outbox_dirty_update) {
            .set => self.outbox_dirty = true,
            .clear => if (!self.retry_requested) {
                self.outbox_dirty = false;
            },
            .unchanged => {},
        }
        self.retry_requested = false;
        switch (result.outbox_report) {
            .finished => |failure| self.outbox_failure = failure,
            .unchanged => {},
        }
        if (result.verifications) |snapshot| {
            self.verifications.deinit();
            self.verifications = snapshot;
        }
        var typing_changed = false;
        for (result.typing_updates.items) |*tu| {
            typing_changed = true;
            if (self.typing_rooms.fetchRemove(tu.room_id)) |old| {
                gpa.free(old.key);
                for (old.value) |u| gpa.free(u);
                gpa.free(old.value);
            }
            if (tu.user_ids.len > 0) {
                self.typing_rooms.put(gpa, tu.room_id, tu.user_ids) catch tu.deinit();
            } else {
                tu.deinit();
            }
        }
        result.typing_updates.deinit(gpa);
        self.receipts.merge(&result.receipts);
        result.receipts.deinit();
        if (result.presence.users.count() > 0) self.has_presence = true;
        self.presence.merge(&result.presence);
        result.presence.deinit();
        // Dropping a notification under memory pressure loses nothing.
        if (self.notices.appendSlice(session_mod.zeroing_gpa, result.notices.items)) |_| {
            result.notices.deinit(session_mod.zeroing_gpa);
        } else |_| Notices.free(&result.notices);
        if (result.calls.items.len == 0) {
            result.calls.deinit();
        } else self.calls.append(gpa, result.calls) catch result.calls.deinit();
        for (result.completed_actions.items) |*action| {
            self.notePresence(action, now_ms);
            self.completeAction(action.*);
        }
        result.completed_actions.deinit(gpa);
        if (result.completed_commands.items.len > 0) {
            if (self.completed_commands.items.len == 0) {
                self.completed_commands = result.completed_commands;
                result.completed_commands = .empty;
            } else {
                // Only hit if caller did not drain between steps; append then release source buffer.
                self.completed_commands.appendSlice(gpa, result.completed_commands.items) catch {
                    freeCommandList(&result.completed_commands);
                };
                if (result.completed_commands.items.len > 0) {
                    result.completed_commands.deinit(gpa);
                    result.completed_commands = .empty;
                }
            }
        }
        switch (result.kind) {
            .rooms => |r| {
                self.rooms.deinit();
                self.rooms = r.snapshot;
                self.room_changes += 1;
                if (r.synced) self.syncs += 1;
                self.loaded = true;
                self.verified = r.verified;
                if (r.synced) {
                    self.ready = true;
                    self.reconnects = 0;
                }
                return true;
            },
            .offline => |o| {
                const was_offline = self.offline;
                self.offline = true;
                self.server_delay_ms = o.retry_after_ms;
                self.ready = false;
                self.sync_retried_after_refresh = false;
                return !was_offline or o.outbox_changed or typing_changed;
            },
            .retry_sync => {
                self.sync_retried_after_refresh = true;
                return false;
            },
            .storage_failed => {
                self.storage_failed = true;
                self.loaded = false;
                self.ready = false;
                // Surface any commands queued while the failed batch was in flight back to the UI
                // as failed so their drafts are preserved and composers never lock.
                if (self.commands.items.len > 0) {
                    markAllCommandsFailed(self.commands.items);
                    if (self.completed_commands.items.len == 0) {
                        self.completed_commands = self.commands;
                        self.commands = .empty;
                    } else {
                        self.completed_commands.appendSlice(gpa, self.commands.items) catch {
                            freeCommandList(&self.commands);
                        };
                        if (self.commands.items.len > 0) {
                            self.commands.deinit(gpa);
                            self.commands = .empty;
                        }
                    }
                }
                return false;
            },
            .session_invalid => |reason| {
                self.invalid_reason = reason;
                self.ready = false;
                return false;
            },
        }
    }

    fn applySyncPollResult(self: *Worker, result: SyncPollResult, was_canceled: bool) bool {
        switch (result) {
            .updated => |u| {
                self.sliding.unknown_pos_retried = false;
                if (u.fell_back_to_v3) {
                    self.sliding.mode = .unsupported;
                    self.sliding.probe_retry_at = null;
                } else if (self.sliding.mode == .enabled) {
                    self.sliding.advanceWindow(u.list_totals);
                }
                if (self.pending_sync_update) |*old| old.deinit(gpa);
                SlidingSync.freeLiveRooms(self.pending_live_rooms);
                self.pending_sync_update = u.update;
                self.pending_live_rooms = u.live_rooms;
                self.pending_connection_reset = u.connection_reset;
                self.pending_suppress_notifications = u.suppress_notifications;
                self.sync_retried_after_refresh = false;
                return false;
            },
            .sliding_reset => |r| {
                var failure = r.failure;
                self.sliding.resetWindow();
                // Position expiration forces a fresh MSC4186 connection that omits historical
                // device-list deltas; immediately block encrypted sends until refreshed.
                self.crypto.markRefreshRequired();
                if (r.had_pos and !self.sliding.unknown_pos_retried) {
                    failure.deinit();
                    self.sliding.unknown_pos_retried = true;
                    return false;
                }
                if (was_canceled) {
                    failure.deinit();
                    return false;
                }
                if (self.pending_sync_failure) |*old| old.deinit();
                self.pending_sync_failure = failure;
                return false;
            },
            .failed => |f| {
                var owned = f;
                if (was_canceled) {
                    owned.deinit();
                    return false;
                }
                if (self.pending_sync_failure) |*old| old.deinit();
                self.pending_sync_failure = owned;
                return false;
            },
            .canceled => return false,
            .transport_failed => {
                if (was_canceled) return false;
                self.dropClient();
                const was_offline = self.offline;
                self.offline = true;
                self.ready = false;
                self.sync_retried_after_refresh = false;
                return !was_offline;
            },
        }
    }

    pub fn poll(self: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) bool {
        const changed = self.pollWork(io, root, s, store, remembered);
        if (self.invalid_reason != null or self.storage_failed) {
            const kind: Action.Failure.Kind = if (self.storage_failed) .storage else .unauthorized;
            self.media.failQueued(kind);
            while (self.actions.pop()) |action| {
                var owned = action;
                owned.fail(kind);
                self.completeAction(owned);
            }
        }
        const key = if (self.last_key) |*key| key.asKey() else return changed;
        var finished = self.media.poll(io, .{
            .key = key,
            // A work step may replace the tokens of the session.
            .session = if (self.active_job != .work and self.loaded and !self.refresh_needed) s else null,
            .http = if (self.http) |*http| http else null,
            .offline = self.offline,
            .rooms = self.rooms.items,
            .crypto = self.crypto.getStatus(),
            .wake = self.wake,
        });
        defer finished.actions.deinit(gpa);
        if (finished.needs_refresh) self.refresh_needed = true;
        for (finished.actions.items) |action| {
            if (action.outcome != null) {
                self.completeAction(action);
            } else self.actions.append(gpa, action) catch {
                var owned = action;
                owned.deinit();
            };
        }
        return changed;
    }

    fn pollWork(self: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) bool {
        if (!self.deadline_initialized) {
            self.deadline_initialized = true;
            self.token_expires_at = session_mod.nextRefreshDeadline(io, s.expires_in_ms);
        }
        if (self.last_key == null) {
            if (CacheKey.fromSession(root, s)) |key| {
                self.last_key = OwnedCacheKey.fromKey(key) catch null;
            } else |_| {}
        }
        var changed = false;
        switch (self.active_job) {
            .none => {},
            .work => |*work| {
                if (!self.done.load(.acquire)) return false;
                const result = work.future.await(io);
                self.active_job = .none;
                if (self.applyWorkResult(io, result, remembered, std.Io.Clock.real.now(io).toMilliseconds())) changed = true;
            },
            .sync_poll => |*job| {
                if (self.done.load(.acquire)) {
                    const result = job.await(io);
                    self.active_job = .none;
                    if (self.applySyncPollResult(result, false)) changed = true;
                } else if (self.commands.items.len > 0 or self.actions.items.len > 0 or self.refresh_needed or self.retry_requested or (self.sliding.mode == .enabled and self.sliding.subscription_dirty)) {
                    // Only the pure `/sync` long-poll future can be cancelled by UI commands or room changes.
                    const result = job.cancel(io);
                    self.active_job = .none;
                    self.retry_requested = false;
                    if (self.applySyncPollResult(result, true)) changed = true;
                } else {
                    return false;
                }
            },
        }
        // A cache that cannot be opened must not hide that the session ended.
        const verify_only = self.storage_failed and !self.verified and !self.offline;
        if (self.invalid_reason != null or (self.storage_failed and !verify_only)) return changed;

        const actions_offline = self.offline and self.loaded and self.actions.items.len > 0 and self.pending_sync_update == null;
        const need_local_work = !verify_only and (self.commands.items.len > 0 or self.pending_sync_update != null or !self.loaded or actions_offline);
        if (need_local_work) {
            const moved_commands = self.commands;
            self.commands = .empty;
            const moved_update = self.pending_sync_update;
            self.pending_sync_update = null;
            const moved_live_rooms = self.pending_live_rooms;
            self.pending_live_rooms = &.{};
            const moved_reset = self.pending_connection_reset;
            self.pending_connection_reset = false;
            const moved_suppress = self.pending_suppress_notifications;
            self.pending_suppress_notifications = false;
            const moved_actions: std.ArrayList(Action) = if (actions_offline) self.actions else .empty;
            if (actions_offline) self.actions = .empty;
            self.done.store(false, .monotonic);
            const future = io.concurrent(runWork, .{ self, io, WorkContext{
                .root = root,
                .session = s,
                .store = store,
                .remembered = remembered,
                .oauth = self.oauth,
                .local_only = true,
                .cache_only = self.offline,
                .need_verify = !self.verified,
                .retry_token_save = self.pending_token_save,
                .reconcile_needed = self.reconcile_needed,
                .commands = moved_commands,
                .actions = moved_actions,
                .sync_update = moved_update,
                .live_rooms = moved_live_rooms,
                .connection_reset = moved_reset,
                .suppress_notifications = moved_suppress,
            } }) catch {
                // Restore moved state with zero allocation.
                self.commands = moved_commands;
                self.pending_sync_update = moved_update;
                self.pending_live_rooms = moved_live_rooms;
                self.pending_connection_reset = moved_reset;
                self.pending_suppress_notifications = moved_suppress;
                if (actions_offline) self.actions = moved_actions;
                self.offline = true;
                return changed;
            };
            self.active_job = .{ .work = .{ .future = future, .local_only = true } };
            return changed;
        }

        if (self.offline and self.loaded and !self.startReconnect(io)) return changed;

        const need_proactive_refresh = s.refresh_token != null and session_mod.shouldRefreshProactively(io, self.token_expires_at);
        const need_sliding_probe = self.sliding.needsProbe(io);
        // Do not include `reconcile_needed` here: if outbox cleanup fails persistently, `/sync`
        // must still advance between recovery attempts (which run on subsequent work steps or Retry).
        const need_online_work = self.pending_sync_failure != null or
            !self.verified or
            need_sliding_probe or
            self.outbox_dirty or
            need_proactive_refresh or
            self.refresh_needed or
            self.actions.items.len > 0 or
            self.crypto.wantsFlush(io) or
            self.client == null;
        if (need_online_work) {
            const moved_failure = self.pending_sync_failure;
            self.pending_sync_failure = null;
            // A step that handles a failed sync ends early.
            const moved_actions: std.ArrayList(Action) = if (moved_failure == null) self.actions else .empty;
            if (moved_failure == null) self.actions = .empty;
            const refresh = self.refresh_needed;
            self.refresh_needed = false;
            self.done.store(false, .monotonic);
            const future = io.concurrent(runWork, .{ self, io, WorkContext{
                .root = root,
                .session = s,
                .store = store,
                .remembered = remembered,
                .oauth = self.oauth,
                .local_only = false,
                .cache_only = false,
                .need_verify = !self.verified,
                .verify_only = verify_only,
                .probe_sliding = need_sliding_probe,
                .retry_token_save = self.pending_token_save,
                .reconcile_needed = self.reconcile_needed,
                .sync_retried_after_refresh = self.sync_retried_after_refresh,
                .refresh = refresh,
                .hold_outbox = self.outbox_held,
                .actions = moved_actions,
                .sync_failure = moved_failure,
            } }) catch {
                self.pending_sync_failure = moved_failure;
                self.refresh_needed = refresh;
                if (moved_failure == null) self.actions = moved_actions;
                self.offline = true;
                return changed;
            };
            self.active_job = .{ .work = .{ .future = future, .local_only = false } };
            return changed;
        }

        self.sliding.subscription_dirty = false;
        const subscribed_copy: ?[]u8 = if (self.sliding.mode == .enabled)
            (if (self.sliding.active_room) |rid| gpa.dupe(u8, rid) catch null else null)
        else
            null;
        self.done.store(false, .monotonic);
        const future = io.concurrent(runSyncPoll, .{
            self,
            self.sync_presence,
            self.ready,
            self.sliding.mode,
            self.sliding.windows,
            self.sliding.isExpanding(),
            subscribed_copy,
        }) catch {
            if (subscribed_copy) |room| gpa.free(room);
            self.offline = true;
            return changed;
        };
        self.active_job = .{ .sync_poll = future };
        return changed;
    }

    fn drainCommandsOffUi(io: std.Io, key: CacheKey, commands: []PendingCommand) void {
        var db = key.open(io) catch return;
        defer db.close();
        _ = applyCommands(io, &db, commands);
    }

    /// Deinitialize every `Reader` that uses `crypto` first.
    pub fn deinit(self: *Worker, io: std.Io) void {
        self.media.deinit(io);
        switch (self.active_job) {
            .none => {},
            .sync_poll => |*job| {
                var result = job.cancel(io);
                result.deinit();
            },
            .work => |*work| {
                // Local-only work (SQLite enqueue/checkpoint/keyring) settles quickly without dropping writes.
                var result = if (work.local_only) work.future.await(io) else work.future.cancel(io);
                result.deinit();
            },
        }
        self.active_job = .none;
        // Drain any accepted commands off the UI thread before tearing down.
        if (self.commands.items.len > 0) {
            if (self.last_key) |*owned_key| {
                if (io.concurrent(drainCommandsOffUi, .{ io, owned_key.asKey(), self.commands.items })) |job_val| {
                    var job = job_val;
                    job.await(io);
                } else |_| {}
            }
        }
        if (self.last_key) |*k| k.deinit();
        if (self.pending_sync_update) |*u| u.deinit(gpa);
        SlidingSync.freeLiveRooms(self.pending_live_rooms);
        if (self.pending_sync_failure) |*f| f.deinit();
        freeCommandList(&self.commands);
        freeCommandList(&self.completed_commands);
        freeActionList(&self.actions);
        freeActionList(&self.completed_actions);
        if (self.moderation_focus) |*action| action.deinit();
        self.verifications.deinit();
        Notices.free(&self.notices);
        for (self.calls.items) |*batch| batch.deinit();
        self.calls.deinit(gpa);
        var typing_iter = self.typing_rooms.iterator();
        while (typing_iter.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            for (entry.value_ptr.*) |u| gpa.free(u);
            gpa.free(entry.value_ptr.*);
        }
        self.typing_rooms.deinit(gpa);
        self.receipts.deinit();
        self.presence.deinit();
        self.crypto.deinit();
        self.dropClient();
        self.sliding.deinit();
        if (self.http) |*http| http.deinit();
        self.rooms.deinit();
        self.* = .{ .wake = self.wake };
    }
};

pub const Reader = struct {
    pub const default_page_size: usize = 50;
    pub const page_step: usize = 50;
    pub const max_pinned_limit: usize = 4096;
    const max_batch_rows: u32 = 50;

    const ReadResult = struct {
        messages: Messages,
        has_older: bool,
        applied_limit: usize,
        gap: ?Store.Gap = null,
    };

    pub const Filter = enum {
        all,
        /// Only messages with `media`, for a media and files browser.
        media,
    };
    /// Events searched per wanted media message.
    const media_scan_factor = 40;

    /// As that of `Worker`.
    wake: Wake = .{},
    /// Decrypts encrypted messages. Set it to `&worker.crypto`, and deinitialize the reader before the worker.
    crypto: ?*Crypto = null,
    /// Users whose messages are left out. Set it before each `poll`, which copies it.
    ignored: []const Text = &.{},
    /// Those of the room, as of the next read.
    moderators: []const Text = &.{},
    shares: []const Locations.Share = &.{},
    filter: Filter = .all,
    /// The server has older or missed messages that `Worker.backfillRoom` can fetch.
    has_server_gap: bool = false,
    /// Where the newest missing range ends. Borrows `messages`.
    gap_token: ?Text = null,
    /// The missing messages belong before the first message whose `position` is at least this.
    gap_position: ?i64 = null,
    job: ?std.Io.Future(?ReadResult) = null,
    done: std.atomic.Value(bool) = .init(false),
    messages: Messages = .{},
    limit: usize = default_page_size,
    requested_limit: ?usize = null,
    pinned_min_pos: ?i64 = null,
    has_older: bool = false,
    loading_older: bool = false,
    failed: bool = false,
    dirty: bool = false,
    /// Reads of this room so far, and the last one that `messages` comes from.
    started: u64 = 0,
    finished: u64 = 0,

    /// What a room showed when the user left it, to show at once when they return.
    pub const Page = struct {
        messages: Messages,
        limit: usize,
        has_older: bool,
        has_server_gap: bool,
        gap_token: ?Text,
        gap_position: ?i64,

        pub fn deinit(self: *Page) void {
            self.messages.deinit();
        }
    };

    /// Moves the shown messages out. Null if there are none.
    pub fn takePage(self: *Reader) ?Page {
        if (self.messages.items.len == 0) return null;
        defer self.messages = .{};
        return .{
            .messages = self.messages,
            .limit = self.limit,
            .has_older = self.has_older,
            .has_server_gap = self.has_server_gap,
            .gap_token = self.gap_token,
            .gap_position = self.gap_position,
        };
    }

    /// Shows a page until the next read replaces it.
    pub fn putPage(self: *Reader, page: Page) void {
        self.messages.deinit();
        self.messages = page.messages;
        self.limit = page.limit;
        self.has_older = page.has_older;
        self.has_server_gap = page.has_server_gap;
        self.gap_token = page.gap_token;
        self.gap_position = page.gap_position;
    }

    /// Expands the cached history window by one page without clearing currently displayed messages.
    /// Keeps `limit` unchanged until the expanded read succeeds so failures do not double-increment.
    pub fn loadOlder(self: *Reader) bool {
        if (self.loading_older or !self.has_older) return false;
        const next_limit = std.math.add(usize, self.limit, page_step) catch return false;
        self.requested_limit = next_limit;
        self.loading_older = true;
        self.dirty = true;
        return true;
    }

    /// Widens the window towards an older message, fourfold per read up to `max_pinned_limit`.
    pub fn loadTowards(self: *Reader) bool {
        if (self.loading_older or !self.has_older or self.limit >= max_pinned_limit) return false;
        self.requested_limit = @min(max_pinned_limit, self.limit *| 4);
        self.loading_older = true;
        self.dirty = true;
        return true;
    }

    pub fn setLimit(self: *Reader, limit: usize) void {
        self.limit = @max(default_page_size, limit);
        self.requested_limit = null;
    }

    /// Pins a minimum SQLite timeline position that live refreshes keep inside the loaded window
    /// so large incoming sync bursts cannot evict the messages the user is reading.
    pub fn setPinnedMinPos(self: *Reader, pos: ?i64) void {
        self.pinned_min_pos = pos;
    }

    fn effectiveLimit(self: *const Reader) usize {
        return self.requested_limit orelse self.limit;
    }

    const ReadOptions = struct {
        crypto: ?*Crypto,
        filter: Filter = .all,
        /// False for a scan of history, which would flush the cache of decrypted texts.
        cache: bool = true,
        ignored: []const Text = &.{},
        moderators: []const Text = &.{},
        shares: []const Locations.Share = &.{},
    };

    /// What an export reads of a room, always up to the newest message.
    pub const Range = union(enum) {
        /// As many stored events as a timeline with this limit shows.
        window: usize,
        /// At least this many messages, if that many are stored.
        messages: usize,
        all,
    };

    /// Reads and decrypts stored messages, oldest first. Blocks, so call it off the UI thread.
    // ponytail: the whole range is in memory at once. Page it with carried relations if rooms get too large for that.
    pub fn readRange(io: std.Io, key: CacheKey, room_id: Text, range: Range, crypto: ?*Crypto) !Messages {
        var limit: usize = switch (range) {
            inline .window, .messages => |count| count,
            .all => std.math.maxInt(usize),
        };
        while (true) {
            var result = try read(io, key, room_id, false, limit, null, .{ .crypto = crypto, .cache = false });
            if (range != .messages or !result.has_older) return result.messages;
            var count: usize = 0;
            for (result.messages.items) |m| count += @intFromBool(m.isStored());
            if (count >= range.messages) return result.messages;
            // Edits, reactions and state are events too.
            result.messages.deinit();
            limit *|= 4;
        }
    }

    const LoadedRow = struct {
        position: i64,
        event_id: Text,
        txn_id: ?Text,
        value: std.json.Value,
        encrypted: bool = false,
        decrypted: bool = false,
        decrypt_error: ?Crypto.DecryptError = null,
        trust_state: Crypto.Trust = .none,
        /// It only counts for the rows after it.
        hidden: bool = false,
    };

    /// What an event relates to, which an encrypted one says in plain text.
    const Related = struct {
        rel_type: ?Text = null,
        event_id: ?Text = null,

        fn of(event: std.json.Value) Related {
            const relation = field(field(event, "content") orelse return .{}, "m.relates_to") orelse return .{};
            const answered = if (field(relation, "m.in_reply_to")) |to| string(to, "event_id") else null;
            return .{ .rel_type = string(relation, "rel_type"), .event_id = string(relation, "event_id") orelse answered };
        }

        /// Whether nothing but a message says this about itself.
        fn isMessage(self: Related) bool {
            return std.mem.eql(u8, self.rel_type orelse return true, "m.thread");
        }
    };

    /// Whether a deleted event that cannot be decrypted was a message. The server takes the content of what
    /// is deleted, so one that comes later can also have been a reaction, unless others relate to it.
    fn wasMessage(row: LoadedRow, answered: *const std.StringHashMapUnmanaged(void)) bool {
        const content = field(row.value, "content") orelse return false;
        if (field(content, "ciphertext") == null) return answered.contains(row.event_id);
        return Related.of(row.value).isMessage();
    }

    pub fn normalizeDecryptedEvent(wa: std.mem.Allocator, outer: std.json.Value, inner: std.json.Value, event_id: Text) !std.json.Value {
        if (outer != .object or inner != .object) return inner;
        var merged = try outer.object.clone(wa);
        if (inner.object.get("type")) |t| try merged.put(wa, "type", t);
        if (inner.object.get("content")) |c| try merged.put(wa, "content", c);
        if (!merged.contains("event_id")) try merged.put(wa, "event_id", .{ .string = event_id });
        return .{ .object = merged };
    }

    /// The own reaction events that still count, by target and key.
    fn ownReactions(wa: std.mem.Allocator, rel_view: *const matrix.RelationView, events: []const std.json.Value, self_user: Text) !std.StringHashMapUnmanaged(Text) {
        var own: std.StringHashMapUnmanaged(Text) = .empty;
        for (events) |event| {
            const relation = matrix.relations.decode(event);
            if (relation != .reaction) continue;
            const id = string(event, "event_id") orelse continue;
            if (rel_view.redacted.contains(id)) continue;
            if (!std.mem.eql(u8, string(event, "sender") orelse continue, self_user)) continue;
            try own.put(wa, try std.mem.concat(wa, u8, &.{ relation.reaction.target, "\x00", relation.reaction.key }), id);
        }
        return own;
    }

    fn extractReactions(a: std.mem.Allocator, rel_view: *const matrix.RelationView, event_id: Text, self_user: Text, own: *const std.StringHashMapUnmanaged(Text)) ![]const Reaction {
        const keys = rel_view.reactions.get(event_id) orelse return &.{};
        if (keys.count() == 0) return &.{};
        var out: std.ArrayList(Reaction) = .empty;
        var iter = keys.iterator();
        while (iter.next()) |entry| {
            const count = entry.value_ptr.count();
            if (count == 0) continue;
            try out.append(a, .{
                .key = try a.dupe(u8, entry.key_ptr.*),
                .count = count,
                .reacted_by_me = entry.value_ptr.contains(self_user),
            });
            const lookup = try std.mem.concat(a, u8, &.{ event_id, "\x00", entry.key_ptr.* });
            if (own.get(lookup)) |id| out.items[out.items.len - 1].own_event_id = try a.dupe(u8, id);
        }
        std.mem.sort(Reaction, out.items, {}, struct {
            fn less(_: void, x: Reaction, y: Reaction) bool {
                if (x.count != y.count) return x.count > y.count;
                return std.mem.lessThan(u8, x.key, y.key);
            }
        }.less);
        return out.items;
    }

    fn buildReplyPreview(a: std.mem.Allocator, rel_view: *const matrix.RelationView, target_id: Text) !ReplyPreview {
        const dup_id = try a.dupe(u8, target_id);
        if (rel_view.redacted.contains(target_id)) {
            const sender = if (rel_view.events.get(target_id)) |entry|
                if (entry.event.get("sender")) |s| if (s == .string) try a.dupe(u8, s.string) else null else null
            else
                null;
            return .{ .event_id = dup_id, .sender = sender, .body = "Message deleted", .redacted = true };
        }
        const entry = rel_view.events.get(target_id) orelse return .{ .event_id = dup_id };
        const sender = if (entry.event.get("sender")) |s| if (s == .string) try a.dupe(u8, s.string) else null else null;
        const body = if (rel_view.content(target_id)) |eff|
            if (try contentPreview(a, eff)) |shown| try a.dupe(u8, shown) else null
        else
            null;
        return .{ .event_id = dup_id, .sender = sender, .body = body, .redacted = false };
    }

    fn read(io: std.Io, key: CacheKey, id: Text, offline: bool, limit: usize, pinned_min_pos: ?i64, options: ReadOptions) !ReadResult {
        var db = try key.open(io);
        defer db.close();
        var result: Messages = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();

        // Zeroing scratch arena for raw/decrypted JSON trees and RelationView.
        var work_arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa);
        defer work_arena.deinit();
        const wa = work_arena.allocator();

        // Read outbox BEFORE timeline so a concurrent `db.save` + outbox delete between queries
        // can at most return both copies (deduplicated below) and never hide a message briefly.
        var outbox_entries = try db.roomOutbox(gpa, id);
        defer outbox_entries.deinit();

        var loaded: std.ArrayList(LoadedRow) = .empty;
        var relation_events: std.ArrayList(std.json.Value) = .empty;
        var seen_events: std.StringHashMapUnmanaged(void) = .empty;
        var seen_txns: std.StringHashMapUnmanaged(void) = .empty;
        var before: ?i64 = null;
        var loaded_rows: usize = 0;
        var media_candidates: usize = 0;
        var exhausted = false;
        while (true) {
            const need_limit = switch (options.filter) {
                .all => loaded_rows < limit,
                .media => media_candidates < limit and loaded_rows < limit *| media_scan_factor,
            };
            const need_pin = if (options.filter == .media) false else if (pinned_min_pos) |min_pos|
                loaded_rows < max_pinned_limit and (before == null or before.? > min_pos)
            else
                false;
            if (!need_limit and !need_pin) break;
            try io.checkCancel();
            const want: usize = if (options.filter == .media) max_batch_rows else if (need_limit) limit - loaded_rows else @min(max_batch_rows, max_pinned_limit - loaded_rows);
            const batch: u32 = @intCast(@min(want, max_batch_rows));
            if (batch == 0) break;
            var rows = try db.timeline(gpa, id, before, batch);
            defer rows.deinit();
            for (rows.items) |row| {
                before = row.position;
                const eid = try a.dupe(u8, row.event_id);
                try seen_events.put(a, eid, {});
                const raw_copy = try wa.dupe(u8, row.event.bytes);
                const parsed = matrix.parseJson(wa, raw_copy) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                const txn_id = if (field(parsed.value, "unsigned")) |u|
                    if (string(u, "transaction_id")) |t| try a.dupe(u8, t) else null
                else
                    null;
                if (txn_id) |txn| try seen_txns.put(a, txn, {});

                var item: LoadedRow = .{
                    .position = row.position,
                    .event_id = eid,
                    .txn_id = txn_id,
                    .value = parsed.value,
                };
                const kind = string(parsed.value, "type") orelse "";
                if (std.mem.eql(u8, kind, "m.room.encrypted")) {
                    item.encrypted = true;
                    if (options.crypto) |crypto| {
                        switch (try if (options.cache) crypto.decrypt(io, wa, id, row.event_id, row.event) else crypto.decryptUncached(io, wa, id, row.event_id, row.event)) {
                            .failed => |reason| item.decrypt_error = reason,
                            .event => |inner| {
                                item.decrypted = true;
                                item.trust_state = inner.trust;
                                item.value = try normalizeDecryptedEvent(wa, parsed.value, inner.value, eid);
                            },
                        }
                    } else {
                        item.decrypt_error = if (Crypto.enabled) .crypto_unavailable else .crypto_disabled;
                    }
                }
                // What they took back stays gone, and what they pinned stays pinned.
                if (Ignored.has(options.ignored, string(parsed.value, "sender") orelse "")) {
                    if (matrix.relations.decode(item.value) == .redaction) {
                        try relation_events.append(wa, item.value);
                        continue;
                    }
                    if (!std.mem.eql(u8, kind, "m.room.pinned_events")) continue;
                    item.hidden = true;
                }
                if (options.filter == .media) {
                    if (field(item.value, "content")) |c_val| {
                        if (try Media.parse(wa, c_val) != null) media_candidates += 1;
                    }
                }
                try relation_events.append(wa, item.value);
                try loaded.append(wa, item);
            }
            loaded_rows += rows.items.len;
            if (rows.items.len < batch) {
                exhausted = true;
                break;
            }
        }
        var has_older = false;
        if (!exhausted and before != null) {
            try io.checkCancel();
            var probe = try db.timeline(gpa, id, before, 1);
            defer probe.deinit();
            has_older = probe.items.len > 0;
        }

        var rel_view = try matrix.RelationView.init(wa, relation_events.items);
        defer rel_view.deinit();
        const own_reactions = try ownReactions(wa, &rel_view, relation_events.items, key.user_id);

        var list: std.ArrayList(Message) = .empty;
        var pinned: ?std.json.Value = null;
        var replies: Polls.Replies = .{};
        var beacons: Locations.Beacons = .{};
        var answered: std.StringHashMapUnmanaged(void) = .empty;
        for (loaded.items, 0..) |row, index| {
            if (Related.of(row.value).event_id) |id_answered| try answered.put(wa, id_answered, {});
            const is_redacted = rel_view.redacted.contains(row.event_id);
            if (!is_redacted) try replies.add(wa, row.value, loaded.items.len - index);
            try beacons.add(wa, row.value, loaded.items.len - index, is_redacted);
        }
        var history: CallHistory = .{};
        for (0..loaded.items.len) |index| {
            const row = loaded.items[loaded.items.len - 1 - index];
            if (options.filter == .all and !row.hidden) try history.add(wa, row.value);
        }
        const now_ms: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
        var covers: std.ArrayList(Text) = .empty;
        // Iterate oldest -> newest (loaded was queried newest -> oldest).
        var idx = loaded.items.len;
        while (idx > 0) {
            idx -= 1;
            const row = loaded.items[idx];
            const shown_before = list.items.len;
            defer if (list.items.len == shown_before) {
                // Without memory, a receipt shows further up.
                if (list.items.len > 0) covers.append(a, row.event_id) catch {};
            } else {
                if (shown_before > 0) list.items[shown_before - 1].covers = covers.items;
                covers = .empty;
            };
            const kind = string(row.value, "type") orelse continue;
            const relation = matrix.relations.decode(row.value);
            if (relation == .redaction or relation == .reaction or relation == .edit) continue;

            if (std.mem.eql(u8, kind, "m.room.pinned_events")) {
                defer pinned = pinnedIn(field(row.value, "content")) orelse pinned;
                if (options.filter == .media or row.encrypted or row.hidden) continue;
                var pin = try pinRow(a, row.value, pinned) orelse continue;
                pin.position = row.position;
                pin.event_id = row.event_id;
                try list.append(a, pin);
                continue;
            }
            if (options.filter == .all and !row.hidden) if (history.card(row.value, key.user_id, now_ms)) |card| {
                var env = try messageEnvelope(a, row.value, try card.line(a)) orelse continue;
                env.call = card;
                env.position = row.position;
                env.event_id = row.event_id;
                env.encrypted = row.encrypted;
                env.decrypted = row.decrypted;
                try list.append(a, env);
                continue;
            };
            const is_message = std.mem.eql(u8, kind, "m.room.message");
            const is_undecrypted = row.encrypted and !row.decrypted;
            const is_poll = Polls.typeOf(kind) == .start;
            const is_sticker = std.mem.eql(u8, kind, "m.sticker");
            const is_place = Locations.isType(kind);
            const is_share = Locations.isShare(kind);
            if (!is_message and !is_undecrypted and !is_poll and !is_sticker and !is_place and !is_share) continue;

            const is_redacted = rel_view.redacted.contains(row.event_id);
            // Without its content, nobody knows whether it started a share or ended one.
            if (is_share and (is_redacted or row.encrypted)) continue;
            if (is_undecrypted) {
                if (is_redacted and !wasMessage(row, &answered)) continue;
                // A reaction without its key is still no message.
                if (std.mem.eql(u8, Related.of(row.value).rel_type orelse "", "m.annotation")) continue;
            }
            var msg: Message = if (is_redacted) blk: {
                if (options.filter == .media) continue;
                var env = try messageEnvelope(a, row.value, "Message deleted") orelse continue;
                env.redacted = true;
                break :blk env;
            } else if (is_undecrypted) blk: {
                if (options.filter == .media) continue;
                break :blk try messageEnvelope(a, row.value, "Encrypted message") orelse continue;
            } else if (is_poll) blk: {
                if (options.filter == .media) continue;
                const content = field(row.value, "content") orelse continue;
                const found = try replies.poll(a, row.event_id, string(row.value, "sender") orelse continue, content, key.user_id, options.moderators);
                // What is no valid poll still has a text.
                const text = if (found) |f| f.poll.question else Polls.textOf(content) orelse continue;
                var env = try messageEnvelope(a, row.value, text) orelse continue;
                if (found) |f| {
                    env.poll = f.poll;
                    env.edited = f.edited;
                }
                break :blk env;
            } else if (is_sticker) blk: {
                // It is no file that somebody shared.
                if (options.filter == .media) continue;
                const content = field(row.value, "content") orelse continue;
                var env = try messageEnvelope(a, row.value, string(content, "body") orelse "Sticker") orelse continue;
                env.sticker = true;
                env.media = try stickerMedia(a, content);
                break :blk env;
            } else if (is_share or is_place) blk: {
                if (options.filter == .media) continue;
                const place = if (is_share)
                    try beacons.location(a, row.value, row.event_id, loaded.items.len - idx, options.shares) orelse continue
                else
                    try Locations.parse(a, rel_view.content(row.event_id) orelse field(row.value, "content") orelse continue) orelse continue;
                var env = try messageEnvelope(a, row.value, place.description orelse if (is_share) "Live location" else "Location") orelse continue;
                env.location = place;
                break :blk env;
            } else blk: {
                const eff = rel_view.content(row.event_id) orelse field(row.value, "content") orelse continue;
                break :blk try messageWithContent(a, row.value, eff) orelse continue;
            };

            if (options.filter == .media and msg.media == null) continue;

            msg.position = row.position;
            msg.event_id = row.event_id;
            msg.transaction_id = row.txn_id;
            msg.encrypted = row.encrypted;
            msg.decrypted = row.decrypted;

            // Of what is deleted, nothing is left to read or to trust.
            if (!is_redacted) {
                msg.decrypt_error = row.decrypt_error;
                msg.trust_state = row.trust_state;
                msg.verified = row.trust_state == .verified;
                if (!is_poll) if (rel_view.events.get(row.event_id)) |entry| {
                    msg.edited = entry.edit != null;
                };
                msg.reactions = try extractReactions(a, &rel_view, row.event_id, key.user_id, &own_reactions);
                if (rel_view.replyTo(row.event_id)) |target_id| {
                    msg.reply_to = try buildReplyPreview(a, &rel_view, target_id);
                }
                if (field(row.value, "content")) |content| if (field(content, "m.relates_to")) |related| {
                    msg.has_rel_type = field(related, "rel_type") != null;
                };
                if (relation == .thread) {
                    msg.thread_root_id = try a.dupe(u8, relation.thread.root);
                }
                msg.thread_reply_count = rel_view.threadCount(row.event_id);
            }
            // What answers another message is no root.
            if (msg.has_rel_type or msg.reply_to != null) msg.starts_thread = false;
            try list.append(a, msg);
        }
        if (list.items.len > 0) list.items[list.items.len - 1].covers = covers.items;

        if (options.filter == .all) for (outbox_entries.items) |entry| {
            if (seen_txns.contains(entry.transaction_id)) continue;
            if (entry.event_id) |eid| if (seen_events.contains(eid)) continue;
            const delivery: Delivery = switch (entry.status) {
                .pending => if (offline) .queued_offline else .pending,
                .sent => .sent,
                .failed => .failed,
            };
            var queued: Message = .{
                .sender = try a.dupe(u8, key.user_id),
                .body = try a.dupe(u8, entry.body),
                .time = "",
                .timestamp_ms = null,
                .delivery = delivery,
                .transaction_id = try a.dupe(u8, entry.transaction_id),
                .msgtype = if (entry.msgtype == .emote) "m.emote" else null,
            };
            if (entry.formatted_body) |html| try queued.setHtml(a, html);
            try list.append(a, queued);
        };
        result.items = list.items;
        const gap = RoomActions.newestGap((try db.gaps(a, id)).items);
        return .{
            .messages = result,
            .has_older = has_older,
            .applied_limit = if (options.filter == .media) limit else @max(limit, loaded_rows),
            .gap = gap,
        };
    }

    /// Frees `arena`, which has `options.ignored`.
    fn run(self: *Reader, io: std.Io, key: CacheKey, id: Text, offline: bool, limit: usize, pinned_min_pos: ?i64, options: ReadOptions, arena: std.heap.ArenaAllocator, wake: Wake) ?ReadResult {
        defer {
            var owned = arena;
            owned.deinit();
        }
        defer {
            self.done.store(true, .release);
            wake.call();
        }
        return read(io, key, id, offline, limit, pinned_min_pos, options) catch null;
    }

    pub fn poll(self: *Reader, io: std.Io, root: Text, s: *const Session, id: Text, offline: bool) void {
        if (self.job) |*job| {
            if (!self.done.load(.acquire)) return;
            const result = job.await(io);
            self.job = null;
            self.failed = result == null;
            if (result) |res| {
                self.messages.deinit();
                self.messages = res.messages;
                self.finished = self.started;
                self.has_older = res.has_older;
                self.has_server_gap = res.gap != null;
                self.gap_token = if (res.gap) |gap| gap.to else null;
                self.gap_position = if (res.gap) |gap| gap.position else null;
                self.limit = res.applied_limit;
                if (self.requested_limit) |req| {
                    if (res.applied_limit >= req) {
                        self.requested_limit = null;
                        self.loading_older = false;
                    }
                } else {
                    self.loading_older = false;
                }
            } else {
                // Revert pending limit expansion on failure so Retry/next click does not double-increment.
                self.requested_limit = null;
                self.loading_older = false;
            }
        }
        if (self.dirty) {
            self.dirty = false;
            const key = CacheKey.fromSession(root, s) catch {
                self.failed = true;
                self.requested_limit = null;
                self.loading_older = false;
                return;
            };
            self.done.store(false, .monotonic);
            self.started += 1;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            self.job = self.start(io, key, id, offline, &arena) catch {
                arena.deinit();
                self.failed = true;
                self.requested_limit = null;
                self.loading_older = false;
                return;
            };
        }
    }

    /// The job owns `arena` unless this fails.
    fn start(self: *Reader, io: std.Io, key: CacheKey, id: Text, offline: bool, arena: *std.heap.ArenaAllocator) !std.Io.Future(?ReadResult) {
        // A sync replaces the list while the job runs.
        const ignored = try Action.clone(arena.allocator(), self.ignored);
        const allowed = try Action.clone(arena.allocator(), self.moderators);
        const shares = try Action.clone(arena.allocator(), self.shares);
        return io.concurrent(run, .{ self, io, key, id, offline, self.effectiveLimit(), self.pinned_min_pos, ReadOptions{ .crypto = self.crypto, .filter = self.filter, .ignored = ignored, .moderators = allowed, .shares = shares }, arena.*, self.wake });
    }

    pub fn deinit(self: *Reader, io: std.Io) void {
        if (self.job) |*job| if (job.cancel(io)) |result| {
            var res = result;
            res.messages.deinit();
        };
        self.messages.deinit();
        self.* = .{ .crypto = self.crypto, .filter = self.filter, .wake = self.wake };
    }
};

test {
    std.testing.refAllDecls(Action);
    std.testing.refAllDecls(Crypto);
    std.testing.refAllDecls(Media);
    std.testing.refAllDecls(RoomActions);
    _ = @import("client/tests.zig");
}

test "Matrix numeric timestamps survive decoding and encrypted content stays hidden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const item = (try message(arena.allocator(),
        \\{"type":"m.room.encrypted","sender":"@test:example.org","origin_server_ts":3720000,"content":{}}
    )).?;
    try std.testing.expectEqualStrings("01:02", item.time);
    try std.testing.expectEqualStrings("Encrypted message", item.body);
}

fn seedCachedRoom(io: std.Io, root: Text, s: *const Session) !void {
    const key = try CacheKey.fromSession(root, s);
    var db = try key.open(io);
    defer db.close();
    const raw_batch =
        \\{"next_batch":"s1","rooms":{"join":{"!cached:matrix.test":{"state_after":{"events":[{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$s1","origin_server_ts":1000,"content":{"name":"Offline room"}}]},"timeline":{"events":[{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":3720000,"content":{"msgtype":"m.text","body":"Cached hello"}}]}}}}}
    ;
    var parsed = try matrix.sync.parseBatch(gpa, raw_batch);
    defer parsed.deinit();
    var store = matrix.SyncStore.init(gpa);
    defer store.deinit();
    var changes = try store.apply(null, &parsed.value);
    defer changes.deinit();
    try db.save(gpa, changes);
}

fn finishActiveJob(worker: *Worker, io: std.Io, remembered: bool) !bool {
    for (0..400) |_| {
        if (worker.active_job == .none) return false;
        if (worker.done.load(.acquire)) {
            switch (worker.active_job) {
                .none => return false,
                .work => |*work| {
                    const res = work.future.await(io);
                    worker.active_job = .none;
                    return worker.applyWorkResult(io, res, remembered, std.Io.Clock.real.now(io).toMilliseconds());
                },
                .sync_poll => |*job| {
                    const res = job.await(io);
                    worker.active_job = .none;
                    return worker.applySyncPollResult(res, false);
                },
            }
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.WorkerTimeout;
}

fn runOneStep(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    if (worker.active_job == .none) _ = worker.poll(io, root, s, store, remembered);
    _ = try finishActiveJob(worker, io, remembered);
}

fn runSyncCycle(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    const start_ready = worker.ready;
    for (0..8) |_| {
        _ = worker.poll(io, root, s, store, remembered);
        if (worker.active_job == .none) return;
        const was_sync = worker.active_job == .sync_poll;
        const changed = try finishActiveJob(worker, io, remembered);
        if (worker.offline or worker.storage_failed or worker.invalid_reason != null) return;
        if (was_sync and worker.pending_sync_update != null) {
            try runOneStep(worker, io, root, s, store, remembered);
            return;
        }
        if (changed and !start_ready and worker.ready) return;
    }
    return error.WorkerTimeout;
}

fn pollWorkerOnce(worker: *Worker, io: std.Io, root: Text, s: *Session, store: SecretStore, remembered: bool) !void {
    if (!worker.loaded) {
        try runOneStep(worker, io, root, s, store, remembered);
        return;
    }
    try runSyncCycle(worker, io, root, s, store, remembered);
}

test "offline restore loads cached rooms and timeline without sending any network request" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *session_mod.TestServer, _: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            return .{ .status = "500 Internal Server Error", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_offline",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    worker.startOffline();

    try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.loaded);
    try std.testing.expect(worker.offline);
    try std.testing.expect(!worker.ready);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expectEqualStrings("Offline room", worker.rooms.items[0].title);
    // Polling again while offline must stay idle and send zero requests.
    _ = worker.poll(io, root, &s, .unavailable, false);
    try std.testing.expect(!worker.isBusy());
    try std.testing.expectEqual(@as(usize, 0), server.requests.load(.acquire));

    var reader: Reader = .{ .dirty = true };
    defer reader.deinit(io);
    for (0..1000) |_| {
        reader.poll(io, root, &s, "!cached:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.ReaderTimeout;
    try std.testing.expect(!reader.failed);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqualStrings("Cached hello", reader.messages.items[0].body);
    try std.testing.expectEqual(@as(usize, 0), server.requests.load(.acquire));
}

test "the first sync after a start or a reconnect does not wait at the server, and later ones do" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Seen = struct { immediate: std.atomic.Value(usize) = .init(0), waiting: std.atomic.Value(usize) = .init(0) };
    var seen: Seen = .{};
    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const counts: *Seen = @ptrCast(@alignCast(s.userdata.?));
                const is_immediate = std.mem.find(u8, target, "?timeout=0&") != null;
                _ = (if (is_immediate) &counts.immediate else &counts.waiting).fetchAdd(1, .monotonic);
                return switch (s.mode.load(.acquire)) {
                    1 => .{ .status = "500 Internal Server Error", .body = "{}" },
                    2 => .{ .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"slow down\",\"retry_after_ms\":1}" },
                    else => .{ .status = "200 OK", .body = "{\"next_batch\":\"s1\"}" },
                };
            }
            if (std.mem.endsWith(u8, target, "/whoami")) return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\"}" };
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &seen;

    var url_buf: [64]u8 = undefined;
    var s = try Session.init(gpa, .{
        .base_url = try server.baseUrl(&url_buf),
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
    try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.ready);
    try std.testing.expectEqual(@as(usize, 1), seen.immediate.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), seen.waiting.load(.acquire));

    for ([_]u8{ 1, 2 }) |failing| {
        // An empty answer is enough to be ready, so the next sync waits. Here it fails.
        server.mode.store(failing, .release);
        const waited = seen.waiting.load(.acquire);
        try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
        try std.testing.expect(worker.offline and !worker.ready);
        try std.testing.expect(seen.waiting.load(.acquire) > waited);

        // A server that refuses the immediate sync too is not asked again and again.
        worker.retry();
        try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
        try std.testing.expect(worker.offline and !worker.ready);
        const refused = seen.immediate.load(.acquire);
        // The planned attempt to reconnect would count too if the machine is slow.
        worker.reconnect_at = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(3600));
        for (0..20) |_| {
            _ = worker.poll(io, root, &s, .unavailable, false);
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try std.testing.expectEqual(refused, seen.immediate.load(.acquire));

        server.mode.store(0, .release);
        const long_polls = seen.waiting.load(.acquire);
        worker.retry();
        try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
        try std.testing.expect(worker.ready);
        try std.testing.expectEqual(refused + 1, seen.immediate.load(.acquire));
        try std.testing.expectEqual(long_polls, seen.waiting.load(.acquire));
    }
}

test "sync serializes token refresh, saves rotated tokens, and separates transient from invalid errors" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, auth_header: []const u8, body: []const u8) session_mod.TestServer.Reply {
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                _ = s.sync_calls.fetchAdd(1, .monotonic);
                const mode = s.mode.load(.acquire);
                if (mode == 1) return .{ .status = "500 Internal Server Error", .body = "{}" };
                if (mode == 2) return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"revoked\",\"soft_logout\":true}" };
                if (std.mem.eql(u8, auth_header, "Bearer tok_rotated")) {
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"s2\",\"rooms\":{\"join\":{\"!live:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$n1\",\"origin_server_ts\":2000,\"content\":{\"name\":\"Live room\"}}]}}}}}",
                    };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
            }
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = s.refresh_calls.fetchAdd(1, .monotonic);
                if (std.mem.find(u8, body, "ref_initial") != null) {
                    return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_rotated\",\"refresh_token\":\"ref_rotated\",\"expires_in_ms\":600000}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"bad refresh\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_expired",
        .refresh_token = "ref_initial",
    });
    defer s.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &s, null);

    var worker: Worker = .{};
    defer worker.deinit(io);

    // Step 1: initial local cache load.
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.loaded);
    // Step 2: sync hits 401, refreshes serially, saves rotated tokens, retries sync, succeeds!
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.ready);
    try std.testing.expect(!worker.offline);
    try std.testing.expect(!worker.save_warning);
    try std.testing.expect(!server.overlap_detected.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), server.refresh_calls.load(.acquire));
    try std.testing.expectEqualStrings("tok_rotated", s.access_token);
    try std.testing.expectEqualStrings("ref_rotated", s.refresh_token.?);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expectEqualStrings("Live room", worker.rooms.items[0].title);

    const stored = (try fake.readCopyAlloc(io, gpa)).?;
    defer session_mod.freeSecret(gpa, stored);
    var decoded = try session_mod.decode(gpa, stored);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualStrings("tok_rotated", decoded.access_token);
    try std.testing.expectEqualStrings("ref_rotated", decoded.refresh_token.?);

    // Step 3: transient 500 error marks offline, keeps cached rooms, preserves saved credentials!
    server.mode.store(1, .release);
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.offline);
    try std.testing.expect(worker.invalid_reason == null);
    try std.testing.expect(fake.hasSaved(io));
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);

    // Step 4: retry hits soft_logout 401 -> marks session invalid AND clears saved credentials!
    server.mode.store(2, .release);
    worker.retry();
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.invalid_reason != null);
    try std.testing.expect(!fake.hasSaved(io));
}

test "proactive refresh runs before sync and reports keyring write failures honestly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, auth_header: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = s.refresh_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_proactive\",\"refresh_token\":\"ref_proactive\",\"expires_in_ms\":600000}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                _ = s.sync_calls.fetchAdd(1, .monotonic);
                if (std.mem.eql(u8, auth_header, "Bearer tok_proactive")) {
                    return .{ .status = "200 OK", .body = "{\"next_batch\":\"s1\"}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"old token\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{ .fail_save = true };
    defer fake.deinit();

    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_soon_expired",
        .refresh_token = "ref_1",
        .expires_in_ms = 0,
    });
    defer s.deinit(gpa);

    var worker: Worker = .{};
    defer worker.deinit(io);
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try pollWorkerOnce(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.ready);
    // Proactive refresh ran before the very first /sync call, so only 1 /sync call occurred.
    try std.testing.expectEqual(@as(usize, 1), server.refresh_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), server.sync_calls.load(.acquire));
    try std.testing.expectEqualStrings("tok_proactive", s.access_token);
    try std.testing.expect(worker.save_warning);
    try std.testing.expect(worker.pending_token_save);

    // A subsequent offline error must NOT discard save_warning, and once the keyring recovers,
    // the next work step (e.g. after Retry or sync update) saves the rotated tokens and clears save_warning.
    fake.fail_save = false;
    worker.retry();
    try runOneStep(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(!worker.save_warning);
    try std.testing.expect(!worker.pending_token_save);
    const persisted = (try fake.readCopyAlloc(io, gpa)).?;
    defer session_mod.freeSecret(gpa, persisted);
    var decoded = try session_mod.decode(gpa, persisted);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualStrings("tok_proactive", decoded.access_token);
}

fn readTimeline(reader: *Reader, io: std.Io, root: Text, s: *const Session, room_id: Text, offline: bool) !void {
    reader.dirty = true;
    for (0..1000) |_| {
        reader.poll(io, root, s, room_id, offline);
        if (reader.job == null and !reader.dirty) return;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.ReaderTimeout;
}

fn extractTxnId(target: []const u8) ?[]const u8 {
    const marker = "/send/m.room.message/";
    const idx = std.mem.find(u8, target, marker) orelse return null;
    const raw = target[idx + marker.len ..];
    const q = std.mem.findScalar(u8, raw, '?') orelse raw.len;
    return if (q > 0) raw[0..q] else null;
}

test "outbox enqueue, send, local echo, and sync reconciliation produce zero duplicates" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Capture = struct {
        txn_buf: [64]u8 = undefined,
        txn_len: usize = 0,
        body_buf: [256]u8 = undefined,
        body_len: usize = 0,
        sync_body_buf: [512]u8 = undefined,
        sync_body_len: usize = 0,
    };
    var cap: Capture = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, body: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(srv.userdata.?));
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target)) |txn| {
                const n = srv.send_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    @memcpy(c.txn_buf[0..txn.len], txn);
                    c.txn_len = txn.len;
                    @memcpy(c.body_buf[0..body.len], body);
                    c.body_len = body.len;
                    return .{ .status = "200 OK", .body = "{\"event_id\":\"$sent_1\"}" };
                }
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$sent_2\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const mode = srv.mode.load(.acquire);
                if (mode == 0) {
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"s1\",\"rooms\":{\"join\":{\"!r1:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$n1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"General\"}}]}}}}}",
                    };
                }
                if (mode == 1) {
                    // Deliver synced echo with matching unsigned.transaction_id.
                    const out = std.fmt.bufPrint(&c.sync_body_buf, "{{\"next_batch\":\"s2\",\"rooms\":{{\"join\":{{\"!r1:matrix.test\":{{\"timeline\":{{\"events\":[{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$sent_1\",\"origin_server_ts\":3720000,\"unsigned\":{{\"transaction_id\":\"{s}\"}},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Hello outbox\"}}}}]}}}}}}}}}}", .{c.txn_buf[0..c.txn_len]}) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
                    c.sync_body_len = out.len;
                    return .{ .status = "200 OK", .body = out };
                }
                if (mode == 2) {
                    // Deliver second synced echo matching by event_id only (no unsigned.transaction_id).
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"s3\",\"rooms\":{\"join\":{\"!r1:matrix.test\":{\"timeline\":{\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$sent_2\",\"origin_server_ts\":3780000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Second echo\"}}]}}}}}",
                    };
                }
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_send",
    });
    defer s.deinit(gpa);

    var worker: Worker = .{};
    defer worker.deinit(io);
    var reader: Reader = .{};
    defer reader.deinit(io);

    // Initial cache load + initial sync to discover unencrypted room.
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expect(!worker.rooms.items[0].encrypted);

    // 1. Enqueue durably off the UI thread; local echo appears immediately as pending.
    const req1 = worker.enqueueText("!r1:matrix.test", "Hello outbox") orelse return error.EnqueueFailed;
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    {
        var done_cmds = worker.takeCompletedCommands();
        defer Worker.freeCommandList(&done_cmds);
        try std.testing.expectEqual(@as(usize, 1), done_cmds.items.len);
        try std.testing.expectEqual(req1, done_cmds.items[0].enqueue.request_id);
        try std.testing.expectEqual(Worker.EnqueueStatus.acked, done_cmds.items[0].enqueue.status);
    }
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqualStrings("Hello outbox", reader.messages.items[0].body);
    try std.testing.expectEqual(Delivery.pending, reader.messages.items[0].delivery);
    try std.testing.expectEqual(@as(usize, 0), server.send_calls.load(.acquire));

    // 2. Next worker step flushes pending outbox entry; Reader shows .sent awaiting sync.
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 1), server.send_calls.load(.acquire));
    try std.testing.expect(cap.txn_len == 32);
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.sent, reader.messages.items[0].delivery);

    // 3. Sync delivers remote event with unsigned.transaction_id -> reconciled with zero duplicates and deleted from SQLite.
    server.mode.store(1, .release);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false);
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.synced, reader.messages.items[0].delivery);
    try std.testing.expectEqualStrings("Hello outbox", reader.messages.items[0].body);
    try std.testing.expectEqualStrings("$sent_1", reader.messages.items[0].event_id.?);
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var entries = try db.outbox(gpa);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 0), entries.items.len);
    }

    // 4. Second message reconciled by event_id alone (no unsigned.transaction_id).
    try std.testing.expect(worker.enqueueText("!r1:matrix.test", "Second echo") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false); // enqueue to SQLite
    try runOneStep(&worker, io, root, &s, .unavailable, false); // send -> .sent
    server.mode.store(2, .release);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false); // sync -> reconcile by event_id
    try readTimeline(&reader, io, root, &s, "!r1:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.synced, reader.messages.items[1].delivery);
    try std.testing.expectEqualStrings("Second echo", reader.messages.items[1].body);
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var entries = try db.outbox(gpa);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 0), entries.items.len);
    }
}

test "offline send queues durably, retries with same transaction_id, and reconciles cleanly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Capture = struct {
        txn1_buf: [64]u8 = undefined,
        txn1_len: usize = 0,
        txn2_buf: [64]u8 = undefined,
        txn2_len: usize = 0,
        sync_buf: [512]u8 = undefined,
    };
    var cap: Capture = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(srv.userdata.?));
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target)) |txn| {
                const n = srv.send_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    @memcpy(c.txn1_buf[0..txn.len], txn);
                    c.txn1_len = txn.len;
                    return .{ .status = "503 Service Unavailable", .body = "{}" };
                }
                @memcpy(c.txn2_buf[0..txn.len], txn);
                c.txn2_len = txn.len;
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$retry_ok\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const out = std.fmt.bufPrint(&c.sync_buf, "{{\"next_batch\":\"s2\",\"rooms\":{{\"join\":{{\"!cached:matrix.test\":{{\"timeline\":{{\"events\":[{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$retry_ok\",\"origin_server_ts\":3780000,\"unsigned\":{{\"transaction_id\":\"{s}\"}},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Offline message\"}}}}]}}}}}}}}}}", .{c.txn2_buf[0..c.txn2_len]}) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
                return .{ .status = "200 OK", .body = out };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_retry",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    var reader: Reader = .{};
    defer reader.deinit(io);

    worker.startOffline();
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    // Queue while offline -> zero network requests, persisted in SQLite, shown as queued_offline.
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Offline message") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 0), server.requests.load(.acquire));
    try std.testing.expect(worker.offline);
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", true);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.queued_offline, reader.messages.items[1].delivery);

    // Retry while send returns 503 -> stays pending with same txn id, worker goes offline.
    worker.verified = true;
    worker.retry();
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.offline);
    try std.testing.expectEqual(@as(usize, 1), server.send_calls.load(.acquire));
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var pending = try db.pendingOutbox(gpa);
        defer pending.deinit();
        try std.testing.expectEqual(@as(usize, 1), pending.items.len);
        try std.testing.expectEqualStrings(cap.txn1_buf[0..cap.txn1_len], pending.items[0].transaction_id);
    }

    // Retry again -> succeeds with EXACT SAME transaction_id -> sync reconciles cleanly.
    worker.retry();
    try runOneStep(&worker, io, root, &s, .unavailable, false); // send -> .sent
    try std.testing.expectEqual(@as(usize, 2), server.send_calls.load(.acquire));
    try std.testing.expectEqualStrings(cap.txn1_buf[0..cap.txn1_len], cap.txn2_buf[0..cap.txn2_len]);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false); // sync -> reconcile
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.synced, reader.messages.items[1].delivery);
    try std.testing.expectEqualStrings("Offline message", reader.messages.items[1].body);
}

/// Saves the `total` events of a room in batches as a sync brings them. `eventFn` writes event `index`.
fn seedOutboxRoom(db: *Store, room_id: Text, total: usize, comptime eventFn: fn (*std.Io.Writer, usize) anyerror!void) !void {
    var store = try db.load(gpa);
    defer store.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"next_batch\":\"s{d}\",\"rooms\":{{\"join\":{{\"{s}\":{{\"timeline\":{{\"events\":[", .{ store.rooms.count() + 1, room_id });
    for (0..total) |index| {
        if (index != 0) try w.writeByte(',');
        try eventFn(w, index);
    }
    try w.writeAll("]}}}}}");
    var parsed = try matrix.sync.parseBatch(gpa, out.written());
    defer parsed.deinit();
    var changes = try store.apply(store.next_batch, &parsed.value);
    defer changes.deinit();
    try db.save(gpa, changes);
}

fn plainEvent(w: *std.Io.Writer, index: usize) anyerror!void {
    try w.print("{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$ev_{d}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Message\"}}}}", .{ index, 1000 + index });
}

fn expectOutbox(db: *Store, expected: []const Text) !void {
    var entries = try db.outbox(gpa);
    defer entries.deinit();
    try std.testing.expectEqual(expected.len, entries.items.len);
    for (expected, entries.items) |transaction_id, entry| try std.testing.expectEqualStrings(transaction_id, entry.transaction_id);
}

test "outbox recovery of unsent messages does not read the history of the room" {
    // Recovery asks before each page whether it was canceled.
    const Pages = struct {
        var asked: usize = 0;
        fn checkCancel(_: ?*anyopaque) std.Io.Cancelable!void {
            asked += 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var s = try Session.init(gpa, .{ .base_url = "https://matrix.test", .scheme_policy = session_mod.scheme_policy, .user_id = "@alice:matrix.test", .device_id = "DEV1", .access_token = "tok" });
    defer s.deinit(gpa);
    var db = try (try CacheKey.fromSession(root, &s)).open(std.testing.io);
    defer db.close();
    try seedOutboxRoom(&db, "!r:matrix.test", 1500, plainEvent);
    _ = try db.enqueueOutbox(.{ .room_id = "!r:matrix.test", .transaction_id = "queued", .body = "b" });
    _ = try db.enqueueOutbox(.{ .room_id = "!r:matrix.test", .transaction_id = "refused", .body = "b" });
    try db.markOutboxFailed("refused");

    var vtable = std.testing.io.vtable.*;
    vtable.checkCancel = Pages.checkCancel;
    try std.testing.expect(!try Worker.reconcileAllOutbox(.{ .userdata = std.testing.io.userdata, .vtable = &vtable }, &db));
    try expectOutbox(&db, &.{ "queued", "refused" });
    try std.testing.expect(Pages.asked < 10); // 1500 events are 30 pages.
}

test "outbox recovery finds the echoes that were saved before the outbox knew them" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var s = try Session.init(gpa, .{ .base_url = "https://matrix.test", .scheme_policy = session_mod.scheme_policy, .user_id = "@alice:matrix.test", .device_id = "DEV1", .access_token = "tok" });
    defer s.deinit(gpa);
    const key = try CacheKey.fromSession(root, &s);
    var db = try key.open(io);
    defer db.close();
    try expectOutbox(&db, &.{});
    try std.testing.expect(!try Worker.reconcileAllOutbox(io, &db));

    // The homeserver left the transaction IDs out of the first room.
    try seedOutboxRoom(&db, "!old:matrix.test", 400, plainEvent);
    try seedOutboxRoom(&db, "!new:matrix.test", 60, struct {
        fn write(w: *std.Io.Writer, index: usize) anyerror!void {
            if (index < 58) return plainEvent(w, index);
            const event_type = if (index == 58) "m.room.encrypted" else "m.room.message";
            try w.print("{{\"type\":\"{s}\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$echo_{d}\",\"origin_server_ts\":5000,\"unsigned\":{{\"transaction_id\":\"echo_{d}\"}},\"content\":{{}}}}", .{ event_type, index, index });
        }
    }.write);
    for ([_]struct { Text, Text, ?Text }{
        .{ "!old:matrix.test", "oldest", "$ev_0" },
        .{ "!new:matrix.test", "echo_58", null },
        .{ "!old:matrix.test", "middle", "$ev_200" },
        .{ "!old:matrix.test", "queued", null },
        .{ "!new:matrix.test", "echo_59", null },
        .{ "!new:matrix.test", "other room", "$ev_300" },
        .{ "!old:matrix.test", "newest", "$ev_399" },
        .{ "!old:matrix.test", "no echo yet", "$unknown" },
        .{ "!unknown:matrix.test", "no such room", "$ev_1" },
    }) |entry| {
        const room_id, const transaction_id, const event_id = entry;
        _ = try db.enqueueOutbox(.{ .room_id = room_id, .transaction_id = transaction_id, .body = "b" });
        if (event_id) |id| try db.markOutboxSent(transaction_id, id);
    }
    try std.testing.expect(try Worker.reconcileAllOutbox(io, &db));
    try expectOutbox(&db, &.{ "queued", "other room", "no echo yet", "no such room" });
    try std.testing.expect(!try Worker.reconcileAllOutbox(io, &db));
}

test "a start after a crash sends a message again only if its echo was not saved" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (extractTxnId(target)) |txn| {
                const n = srv.send_calls.fetchAdd(1, .monotonic);
                // The homeserver took the message, but its answer to the first request is lost.
                if (n == 0) return .{ .status = "502 Bad Gateway", .body = "{}" };
                // The same ID gives the same event.
                return .{ .status = "200 OK", .body = if (std.mem.eql(u8, txn, "lost")) "{\"event_id\":\"$lost\"}" else "{\"event_id\":\"$twice\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) return .{
                .status = "200 OK",
                // The gap before it does not matter.
                .body = if (srv.mode.load(.acquire) == 0) "{\"next_batch\":\"e1\"}" else "{\"next_batch\":\"e2\",\"rooms\":{\"join\":{\"!r:matrix.test\":{\"timeline\":{\"limited\":true,\"prev_batch\":\"p\",\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$lost\",\"origin_server_ts\":9000,\"unsigned\":{\"transaction_id\":\"lost\"},\"content\":{\"msgtype\":\"m.text\",\"body\":\"b\"}}]}}}}}",
            };
            return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"none\"}" };
        }
    }.handle);
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    var s = try Session.init(gpa, .{ .base_url = try server.baseUrl(&url_buf), .scheme_policy = session_mod.scheme_policy, .user_id = "@alice:matrix.test", .device_id = "DEV1", .access_token = "tok" });
    defer s.deinit(gpa);
    const key = try CacheKey.fromSession(root, &s);
    {
        var db = try key.open(io);
        defer db.close();
        // As left by a crash between saving a sync and removing its messages from the outbox.
        try seedOutboxRoom(&db, "!r:matrix.test", 80, struct {
            fn write(w: *std.Io.Writer, index: usize) anyerror!void {
                if (index != 75) return plainEvent(w, index);
                try w.writeAll("{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$saved\",\"origin_server_ts\":5000,\"unsigned\":{\"transaction_id\":\"saved\"},\"content\":{}}");
            }
        }.write);
        _ = try db.enqueueOutbox(.{ .room_id = "!r:matrix.test", .transaction_id = "saved", .body = "b" });
        _ = try db.enqueueOutbox(.{ .room_id = "!r:matrix.test", .transaction_id = "lost", .body = "b" });
    }
    for (0..2) |run| {
        var worker: Worker = .{};
        defer worker.deinit(io);
        worker.verified = true;
        for (0..8) |_| {
            if (server.send_calls.load(.acquire) == run) try runOneStep(&worker, io, root, &s, .unavailable, false);
        }
        var db = try key.open(io);
        defer db.close();
        try expectOutbox(&db, &.{"lost"});
        if (run == 0) continue;
        server.mode.store(1, .release);
        try runSyncCycle(&worker, io, root, &s, .unavailable, false);
        try expectOutbox(&db, &.{});
    }
    // Never "saved", and "lost" again with its own ID.
    try std.testing.expectEqual(@as(usize, 2), server.send_calls.load(.acquire));
}

test "terminal send failure marks outbox failed without invalidating session and dismiss deletes it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const mode = srv.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                if (mode == 1) return .{ .status = "200 OK", .body = "{\"algorithm\":\"m.megolm.v1.aes-sha2\"}" };
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target) != null) {
                _ = srv.send_calls.fetchAdd(1, .monotonic);
                return .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"not allowed\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_term",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    var reader: Reader = .{};
    defer reader.deinit(io);

    try runOneStep(&worker, io, root, &s, .unavailable, false);
    // 1. 403 M_FORBIDDEN marks failed without logging user out.
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Forbidden text") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.invalid_reason == null);
    try std.testing.expect(!worker.offline);
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.failed, reader.messages.items[1].delivery);
    const failed_txn = try gpa.dupe(u8, reader.messages.items[1].transaction_id.?);
    defer gpa.free(failed_txn);

    // Dismiss removes the failed entry off the UI thread.
    try std.testing.expect(worker.dismissOutbox(failed_txn));
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 1), reader.messages.items.len);

    // 2. Room encrypted on server -> refuses plaintext send and marks failed.
    server.mode.store(1, .release);
    const sends_before = server.send_calls.load(.acquire);
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Must not send") != null);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(sends_before, server.send_calls.load(.acquire));
    try readTimeline(&reader, io, root, &s, "!cached:matrix.test", false);
    try std.testing.expectEqual(@as(usize, 2), reader.messages.items.len);
    try std.testing.expectEqual(Delivery.failed, reader.messages.items[1].delivery);
}

test "sendText refreshes expired token serially and persists rotated tokens" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Capture = struct {
        txn1_buf: [64]u8 = undefined,
        txn1_len: usize = 0,
        txn2_buf: [64]u8 = undefined,
        txn2_len: usize = 0,
    };
    var cap: Capture = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, auth_header: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(srv.userdata.?));
            if (std.mem.endsWith(u8, target, "/refresh")) {
                _ = srv.refresh_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"access_token\":\"tok_send_rotated\",\"refresh_token\":\"ref_send_rotated\",\"expires_in_ms\":600000}" };
            }
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target)) |txn| {
                const n = srv.send_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    @memcpy(c.txn1_buf[0..txn.len], txn);
                    c.txn1_len = txn.len;
                    return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
                }
                @memcpy(c.txn2_buf[0..txn.len], txn);
                c.txn2_len = txn.len;
                if (std.mem.eql(u8, auth_header, "Bearer tok_send_rotated")) {
                    return .{ .status = "200 OK", .body = "{\"event_id\":\"$rot_ok\"}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"still old\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_send_old",
        .refresh_token = "ref_send_old",
    });
    defer s.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &s, null);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    try runOneStep(&worker, io, root, &s, fake.store(), true);
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Refresh me") != null);
    try runOneStep(&worker, io, root, &s, fake.store(), true); // enqueue
    try runOneStep(&worker, io, root, &s, fake.store(), true); // send -> 401 -> refresh -> retry -> sent!

    try std.testing.expect(!server.overlap_detected.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), server.refresh_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), server.send_calls.load(.acquire));
    try std.testing.expectEqualStrings(cap.txn1_buf[0..cap.txn1_len], cap.txn2_buf[0..cap.txn2_len]);
    try std.testing.expectEqualStrings("tok_send_rotated", s.access_token);
    try std.testing.expectEqualStrings("ref_send_rotated", s.refresh_token.?);

    const saved = (try fake.readCopyAlloc(io, gpa)).?;
    defer session_mod.freeSecret(gpa, saved);
    var decoded = try session_mod.decode(gpa, saved);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualStrings("tok_send_rotated", decoded.access_token);
    try std.testing.expectEqualStrings("ref_send_rotated", decoded.refresh_token.?);
}

test "queuing a message cancels an idle long-poll sync promptly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (extractTxnId(target) != null) {
                _ = srv.send_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$fast\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const n = srv.sync_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    // Hold the first long-poll open until the test releases the server accept loop.
                    for (0..300) |_| {
                        if (srv.stopping.load(.acquire) or srv.mode.load(.acquire) == 1) break;
                        std.Io.sleep(srv.io, .fromMilliseconds(50), .awake) catch break;
                    }
                }
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_fast",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    var worker: Worker = .{};
    defer worker.deinit(io);
    try runOneStep(&worker, io, root, &s, .unavailable, false); // initial cache load
    try runOneStep(&worker, io, root, &s, .unavailable, false); // initial empty outbox check

    // Start the isolated long-poll sync and verify the server actually received `/sync`.
    _ = worker.poll(io, root, &s, .unavailable, false);
    for (0..1000) |_| {
        if (server.sync_calls.load(.acquire) > 0 and worker.isSyncWaiting()) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.Timeout;
    try std.testing.expectEqual(@as(usize, 1), server.sync_calls.load(.acquire));
    try std.testing.expect(worker.isSyncWaiting());

    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Urgent") != null);
    // Poll cancels ONLY the isolated `/sync` long-poll and starts the local enqueue step immediately,
    // even while the server's held `/sync` handler has not yet returned.
    _ = worker.poll(io, root, &s, .unavailable, false);
    const cancel_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(cancel_ms < 2000);
    try std.testing.expect(!worker.isSyncWaiting());
    try runOneStep(&worker, io, root, &s, .unavailable, false); // finish local enqueue
    try runOneStep(&worker, io, root, &s, .unavailable, false); // flushOutbox sends immediately even while /sync is still held!
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), server.send_calls.load(.acquire));
    try std.testing.expect(elapsed_ms < 5000);
    server.mode.store(1, .release);
}

test "deinit drains accepted enqueues to SQLite and storage failure drops advanced sync client" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(srv: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const mode = srv.mode.load(.acquire);
                if (mode == 0) return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
                // After retry from s1, server sees since=s1 again and returns s2 cleanly.
                if (std.mem.find(u8, target, "since=s1") != null) {
                    return .{ .status = "200 OK", .body = "{\"next_batch\":\"s2\"}" };
                }
                return .{ .status = "500 Internal Server Error", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var s = try Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_drain",
    });
    defer s.deinit(gpa);
    try seedCachedRoom(io, root, &s);

    // 1. Enqueue and immediately close Worker before polling -> deinit drains to SQLite.
    {
        var worker: Worker = .{};
        defer worker.deinit(io);
        try runOneStep(&worker, io, root, &s, .unavailable, false); // populates last_key
        try std.testing.expect(worker.enqueueText("!cached:matrix.test", "Sent right before close") != null);
    }
    {
        const key = try CacheKey.fromSession(root, &s);
        var db = try key.open(io);
        defer db.close();
        var entries = try db.outbox(gpa);
        defer entries.deinit();
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expectEqualStrings("Sent right before close", entries.items[0].body);
        _ = try db.deleteOutbox(entries.items[0].transaction_id);
    }

    // 2. Sync poll advances client to s2, then SQLite open fails -> client is dropped so Retry reloads s1.
    var worker: Worker = .{};
    defer worker.deinit(io);
    try runOneStep(&worker, io, root, &s, .unavailable, false); // load cache (s1)
    try runOneStep(&worker, io, root, &s, .unavailable, false); // empty outbox flush
    try runOneStep(&worker, io, root, &s, .unavailable, false); // sync_poll returns s2
    try std.testing.expect(worker.pending_sync_update != null);
    // Fail SQLite open during the save step.
    try runOneStep(&worker, io, "relative/bad/path", &s, .unavailable, false);
    try std.testing.expect(worker.storage_failed);
    try std.testing.expect(worker.client == null);

    // Retry with valid root reloads durable checkpoint s1 and syncs cleanly to s2.
    server.mode.store(1, .release);
    worker.retry();
    try runOneStep(&worker, io, root, &s, .unavailable, false);
    try runSyncCycle(&worker, io, root, &s, .unavailable, false);
    try std.testing.expect(worker.ready);
    try std.testing.expect(!worker.storage_failed);
}

fn seedPagedRoom(io: std.Io, root: Text, s: *const Session, room_id: Text, total: usize) !void {
    const key = try CacheKey.fromSession(root, s);
    var db = try key.open(io);
    defer db.close();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"next_batch\":\"p1\",\"rooms\":{\"join\":{\"");
    try body.appendSlice(gpa, room_id);
    try body.appendSlice(gpa, "\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$sn\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Paged room\"}}]},\"unread_notifications\":{\"notification_count\":4,\"highlight_count\":2},\"timeline\":{\"events\":[");
    for (0..total) |i| {
        if (i > 0) try body.append(gpa, ',');
        const ts: u64 = 1_700_000_000_000 + @as(u64, i) * 60_000;
        const ev = try std.fmt.allocPrint(gpa, "{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$ev_{d:0>3}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Message {d}\"}}}}", .{ i, ts, i });
        defer gpa.free(ev);
        try body.appendSlice(gpa, ev);
    }
    try body.appendSlice(gpa, "]}}}}}");

    var parsed = try matrix.sync.parseBatch(gpa, body.items);
    defer parsed.deinit();
    var store = matrix.SyncStore.init(gpa);
    defer store.deinit();
    var changes = try store.apply(null, &parsed.value);
    defer changes.deinit();
    try db.save(gpa, changes);
}

test "Reader paginates cached history, preserves messages while loading older, and exposes room unread counts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s = try Session.init(gpa, .{
        .base_url = "https://matrix.test",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_page",
    });
    defer s.deinit(gpa);
    try seedPagedRoom(io, root, &s, "!paged:matrix.test", 75);

    var worker: Worker = .{};
    defer worker.deinit(io);
    worker.startOffline();
    try pollWorkerOnce(&worker, io, root, &s, .unavailable, false);
    try std.testing.expectEqual(@as(usize, 1), worker.rooms.items.len);
    try std.testing.expectEqual(@as(u64, 4), worker.rooms.items[0].notification_count);
    try std.testing.expectEqual(@as(u64, 2), worker.rooms.items[0].highlight_count);

    var reader: Reader = .{};
    defer reader.deinit(io);
    try readTimeline(&reader, io, root, &s, "!paged:matrix.test", true);
    try std.testing.expect(!reader.failed);
    try std.testing.expect(reader.has_older);
    try std.testing.expectEqual(@as(usize, 50), reader.messages.items.len);
    // Chronological order: latest 50 events are indices 25..74.
    try std.testing.expectEqualStrings("Message 25", reader.messages.items[0].body);
    try std.testing.expectEqualStrings("Message 74", reader.messages.items[49].body);
    try std.testing.expect(reader.messages.items[0].timestamp_ms != null);

    var date_buf: [14]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01 UTC", formatUtcDate(0, &date_buf));
    try std.testing.expectEqualStrings("2023-11-14 UTC", formatUtcDate(utcDay(1_700_000_000_000), &date_buf));

    // Request older page: existing messages stay visible while loading_older is true.
    try std.testing.expect(reader.loadOlder());
    try std.testing.expect(reader.loading_older);
    try std.testing.expectEqual(@as(usize, 50), reader.messages.items.len);
    for (0..1000) |_| {
        reader.poll(io, root, &s, "!paged:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.ReaderTimeout;
    try std.testing.expect(!reader.loading_older);
    try std.testing.expect(!reader.has_older);
    try std.testing.expectEqual(@as(usize, 75), reader.messages.items.len);
    try std.testing.expectEqualStrings("Message 0", reader.messages.items[0].body);
    try std.testing.expectEqualStrings("Message 74", reader.messages.items[74].body);
}

test "Reader reports has_older false when cached count equals exact page boundary" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s = try Session.init(gpa, .{
        .base_url = "https://matrix.test",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_exact",
    });
    defer s.deinit(gpa);
    try seedPagedRoom(io, root, &s, "!exact:matrix.test", 50);

    var reader: Reader = .{};
    defer reader.deinit(io);
    try readTimeline(&reader, io, root, &s, "!exact:matrix.test", true);
    try std.testing.expectEqual(@as(usize, 50), reader.messages.items.len);
    try std.testing.expect(!reader.has_older);
    try std.testing.expect(!reader.loadOlder());
}

test "Reader reverts requested_limit on failed loadOlder so next retry does not double-increment" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s = try Session.init(gpa, .{
        .base_url = "https://matrix.test",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_retry_limit",
    });
    defer s.deinit(gpa);
    try seedPagedRoom(io, root, &s, "!failpage:matrix.test", 120);

    var reader: Reader = .{};
    defer reader.deinit(io);
    try readTimeline(&reader, io, root, &s, "!failpage:matrix.test", true);
    try std.testing.expectEqual(@as(usize, 50), reader.limit);
    try std.testing.expect(reader.has_older);

    // Fail the expanded read using an invalid root path; applied limit must remain 50.
    try std.testing.expect(reader.loadOlder());
    for (0..1000) |_| {
        reader.poll(io, "relative/bad/path", &s, "!failpage:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.ReaderTimeout;
    try std.testing.expect(reader.failed);
    try std.testing.expect(!reader.loading_older);
    try std.testing.expectEqual(@as(usize, 50), reader.limit);
    try std.testing.expect(reader.requested_limit == null);

    // Subsequent loadOlder advances by exactly one page (50 -> 100), not 150.
    try std.testing.expect(reader.loadOlder());
    for (0..1000) |_| {
        reader.poll(io, root, &s, "!failpage:matrix.test", true);
        if (reader.job == null and !reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.ReaderTimeout;
    try std.testing.expect(!reader.failed);
    try std.testing.expect(!reader.loading_older);
    try std.testing.expectEqual(@as(usize, 100), reader.limit);
    try std.testing.expectEqual(@as(usize, 100), reader.messages.items.len);
    try std.testing.expect(reader.has_older);
}

test "a pin row names the message that is new in the list, and an unpin makes none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { json: Text, before: ?Text = null, row: bool = true, id: ?Text = null };
    const head = "{\"type\":\"m.room.pinned_events\",\"sender\":\"@a:x\",\"origin_server_ts\":1,";
    for ([_]Case{
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{\"pinned\":[\"$1\"]}}", .id = "$1" },
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{\"pinned\":[\"$2\",\"$1\"]},\"unsigned\":{\"prev_content\":{\"pinned\":[\"$1\"]}}}", .id = "$2" },
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{\"pinned\":[\"$1\",\"$2\"]}}", .before = "{\"pinned\":[\"$2\"]}", .id = "$1" },
        // Which one is new is unknown.
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{\"pinned\":[\"$1\",\"$2\"]}}" },
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{\"pinned\":[\"$1\"]},\"unsigned\":{\"prev_content\":{\"pinned\":[\"$1\",\"$2\"]}}}", .row = false },
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{\"pinned\":[]}}", .row = false },
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{\"pinned\":[7]}}", .row = false },
        .{ .json = head ++ "\"state_key\":\"\",\"content\":{}}", .row = false },
        .{ .json = head ++ "\"content\":{\"pinned\":[\"$1\"]}}", .row = false },
    }) |case| {
        const event = try std.json.parseFromSliceLeaky(std.json.Value, a, case.json, .{ .parse_numbers = false });
        const before = if (case.before) |text| pinnedIn(try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})) else null;
        const row = try pinRow(a, event, before);
        try std.testing.expectEqual(case.row, row != null);
        if (case.id) |id| try std.testing.expectEqualStrings(id, row.?.pin.?.event_id.?) else if (row) |found| try std.testing.expectEqual(null, found.pin.?.event_id);
    }
}
