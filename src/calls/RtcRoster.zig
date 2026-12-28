//! Who is in the call of a room, from the older state events and from the sticky ones. One user can be there
//! with several devices. Nothing here waits for a sync: a membership ends when its time is over.
const std = @import("std");
const contracts = @import("RtcContracts.zig");
const rtc = contracts.rtc;
const RtcRoster = @This();
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const RtcSummary = contracts.RtcSummary;

/// Everybody can write memberships, so there is an end to what is kept.
const max_entries = 512;

pub const Entry = struct {
    /// Owns all of `member`.
    arena: std.heap.ArenaAllocator.State,
    member: rtc.Membership,
    /// Of the state event it is from. Empty for a sticky one.
    state_key: Text = "",
    ends_ms: u64,
    /// It ended before its time. Kept until then, so that an old copy of the join cannot bring it back.
    left: bool = false,

    /// The names that this member can have on an SFU: the older service calls it by user and device, and
    /// the homeserver by a hash.
    fn hasIdentity(self: Entry, identity: Text) bool {
        if (self.left) return false;
        var by_hash = false;
        var by_device = self.member.mode == .legacy_state and self.member.transports.len == 0;
        for (self.member.transports) |transport| if (transport == .livekit) {
            by_hash = by_hash or transport.livekit.url != null;
            by_device = by_device or transport.livekit.service_url != null;
        };
        if (by_device) if (self.member.device_id) |device| {
            const sender = self.member.sender;
            if (identity.len == sender.len + 1 + device.len and std.mem.startsWith(u8, identity, sender) and
                identity[sender.len] == ':' and std.mem.endsWith(u8, identity, device)) return true;
        };
        var buffer: [identity_len]u8 = undefined;
        return by_hash and std.mem.eql(u8, identity, hashedIdentity(&buffer, self.member.sender, self.member.member_id));
    }
};

const Base64 = std.base64.standard_no_pad.Encoder;
pub const identity_len = Base64.calcSize(std.crypto.hash.sha2.Sha256.digest_length);

/// The name of a member on an SFU whose tokens come from a homeserver (MSC4195).
pub fn hashedIdentity(buffer: *[identity_len]u8, sender: Text, member_id: Text) Text {
    var hashing: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&.{});
    std.json.Stringify.value([_]Text{ sender, member_id }, .{}, &hashing.writer) catch unreachable; // It cannot fail.
    return Base64.encode(buffer, &hashing.hasher.finalResult());
}

allocator: Allocator,
entries: std.ArrayList(Entry) = .empty,
/// The state of the room was synced, so no entry means that nobody is there.
known: bool = false,
/// The membership of this device.
own: ?[]u8 = null,
has_screen_share: bool = false,

pub fn init(allocator: Allocator) RtcRoster {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *RtcRoster) void {
    for (self.entries.items) |*entry| self.free(entry);
    self.entries.deinit(self.allocator);
    if (self.own) |id| self.allocator.free(id);
    self.* = undefined;
}

fn free(self: *RtcRoster, entry: *Entry) void {
    var arena = entry.arena.promote(self.allocator);
    arena.deinit();
}

/// A server keeps no sticky event longer.
const max_sticky_ms = std.time.ms_per_hour;

/// The sender or their server wrote the start, so one in the future counts as now.
fn endOf(member: rtc.Membership, now_ms: u64) u64 {
    const lifetime = switch (member.mode) {
        .legacy_state => member.expires_ms orelse contracts.names.default_legacy_expires_ms,
        .sticky => @min(member.expires_ms orelse max_sticky_ms, max_sticky_ms),
    };
    return @min(member.created_ts, now_ms) +| lifetime;
}

fn find(self: *const RtcRoster, mode: rtc.MembershipMode, sender: Text, member_id: Text) ?usize {
    for (self.entries.items, 0..) |entry, index| {
        if (entry.member.mode == mode and std.mem.eql(u8, entry.member.sender, sender) and std.mem.eql(u8, entry.member.member_id, member_id)) return index;
    }
    return null;
}

/// Takes a copy of a joined member. State replaces what it says about a device. Of sticky events, which come
/// in any order, the one that lasts longest counts. Theirs need `expires_ms`, which only the event knows.
pub fn ingest(self: *RtcRoster, member: rtc.Membership, now_ms: u64) Allocator.Error!void {
    self.known = true;
    const ends_ms = endOf(member, now_ms);
    const index = self.find(member.mode, member.sender, member.member_id);
    if (index) |i| if (member.mode == .sticky and ends_ms <= self.entries.items[i].ends_ms) return;
    if (ends_ms <= now_ms) {
        if (index) |i| if (member.mode == .legacy_state) self.remove(i);
        return;
    }
    if (index == null and self.entries.items.len >= max_entries) return;
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    const copy = try copyOf(arena.allocator(), member);
    try self.entries.ensureUnusedCapacity(self.allocator, 1);
    if (index) |i| self.remove(i);
    self.entries.appendAssumeCapacity(.{ .arena = arena.state, .member = copy, .ends_ms = ends_ms });
}

fn copyOf(a: Allocator, member: rtc.Membership) Allocator.Error!rtc.Membership {
    var copy = member;
    copy.sender = try a.dupe(u8, member.sender);
    copy.member_id = try a.dupe(u8, member.member_id);
    copy.slot_id = try a.dupe(u8, member.slot_id);
    if (member.device_id) |device| copy.device_id = try a.dupe(u8, device);
    var transports: std.ArrayList(rtc.Transport) = .empty;
    // Nobody can connect to the unknown ones, and their tree belongs to the event.
    for (member.transports) |transport| if (transport == .livekit) {
        var livekit = transport.livekit;
        inline for (@typeInfo(rtc.LiveKit).@"struct".field_names) |name| if (@field(livekit, name)) |text| {
            @field(livekit, name) = try a.dupe(u8, text);
        };
        try transports.append(a, .{ .livekit = livekit });
    };
    copy.transports = transports.items;
    return copy;
}

fn remove(self: *RtcRoster, index: usize) void {
    var entry = self.entries.swapRemove(index);
    self.free(&entry);
}

/// A sticky event ended a membership. It lasts until `until_ms` itself.
pub fn leave(self: *RtcRoster, sender: Text, member_id: Text, until_ms: u64) void {
    self.known = true;
    const entry = &self.entries.items[self.find(.sticky, sender, member_id) orelse return];
    // An older leave is not for a later join.
    if (until_ms < entry.ends_ms) return;
    entry.left = true;
    entry.ends_ms = until_ms;
}

/// Takes the older members that one state event lists. Those that it listed before have left.
pub fn setState(self: *RtcRoster, state_key: Text, members: []const rtc.Membership, now_ms: u64) Allocator.Error!void {
    self.known = true;
    var index: usize = 0;
    while (index < self.entries.items.len) {
        const entry = self.entries.items[index];
        if (entry.member.mode == .legacy_state and std.mem.eql(u8, entry.state_key, state_key)) self.remove(index) else index += 1;
    }
    for (members) |member| {
        try self.ingest(member, now_ms);
        const entry = &self.entries.items[self.find(.legacy_state, member.sender, member.member_id) orelse continue];
        var arena = entry.arena.promote(self.allocator);
        defer entry.arena = arena.state;
        entry.state_key = try arena.allocator().dupe(u8, state_key);
    }
}

/// The user left the room or was removed, so none of their memberships count any more.
pub fn removeUser(self: *RtcRoster, user_id: Text) void {
    var index: usize = 0;
    while (index < self.entries.items.len) {
        if (std.mem.eql(u8, self.entries.items[index].member.sender, user_id)) self.remove(index) else index += 1;
    }
}

pub fn setOwn(self: *RtcRoster, member_id: ?Text) Allocator.Error!void {
    const copy = if (member_id) |id| try self.allocator.dupe(u8, id) else null;
    if (self.own) |old| self.allocator.free(old);
    self.own = copy;
}

/// Drops what is over. True if somebody who was shown is gone.
pub fn expire(self: *RtcRoster, now_ms: u64) bool {
    var changed = false;
    var index: usize = 0;
    while (index < self.entries.items.len) {
        const entry = self.entries.items[index];
        if (entry.ends_ms <= now_ms) {
            changed = changed or !entry.left;
            self.remove(index);
        } else index += 1;
    }
    return changed;
}

pub fn nextExpiry(self: *const RtcRoster) ?u64 {
    var next: ?u64 = null;
    for (self.entries.items) |entry| next = @min(next orelse entry.ends_ms, entry.ends_ms);
    return next;
}

pub fn summary(self: *const RtcRoster) RtcSummary {
    var found: RtcSummary = .{ .participant_count = if (self.known) 0 else null, .has_screen_share = self.has_screen_share };
    // ponytail: quadratic in at most `max_entries`. A map of users if rooms get larger.
    next: for (self.entries.items, 0..) |entry, index| {
        if (entry.left) continue;
        found.device_count += 1;
        if (self.own) |own| if (std.mem.eql(u8, own, entry.member.member_id)) {
            found.joined_locally = true;
        };
        for (self.entries.items[0..index]) |other| if (!other.left and std.mem.eql(u8, other.member.sender, entry.member.sender)) continue :next;
        found.participant_count.? += 1;
    }
    return found;
}

/// The member that goes by this name on the SFU, or null for a stranger.
pub fn match(self: *const RtcRoster, identity: Text) ?rtc.Membership {
    for (self.entries.items) |entry| if (entry.hasIdentity(identity)) return entry.member;
    return null;
}

/// Everyone who is there now. The members live as long as they stay in the roster.
pub fn present(self: *const RtcRoster, a: Allocator) Allocator.Error![]const rtc.Membership {
    var found: std.ArrayList(rtc.Membership) = .empty;
    for (self.entries.items) |entry| if (!entry.left) try found.append(a, entry.member);
    return found.items;
}
