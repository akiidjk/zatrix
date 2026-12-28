//! What stands between a call and an encrypted room. The SFU can hear a call that is only encrypted on the
//! way to it, so such a room takes no part in one until all of these are here and reviewed: an encrypted
//! `m.rtc.member`, keys of each member sent with Olm as `m.rtc.encryption_key`, and frames encrypted with them.
//!
//! This knows whose key is missing, and never holds one: nothing here could use it yet.
const std = @import("std");
const RtcKeys = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Changes only together with the review of what the text above lists.
pub const frame_encryption_available = false;

/// As far as the synced state tells.
pub const Encryption = enum { none, encrypted, unknown };

pub const Key = union(enum) { missing, received: u8 };

members: std.StringArrayHashMapUnmanaged(Key) = .empty,

pub fn deinit(self: *RtcKeys) void {
    self.wipe();
    self.members.deinit(gpa);
    self.* = .{};
}

pub fn wipe(self: *RtcKeys) void {
    for (self.members.keys()) |id| gpa.free(id);
    self.members.clearRetainingCapacity();
}

/// Whether a call may start in a room, in plain text where that is what the room is. Not knowing is a no.
pub fn canJoin(encryption: Encryption) bool {
    return switch (encryption) {
        .none => true,
        .encrypted => frame_encryption_available,
        .unknown => false,
    };
}

/// Tells who is in the call. A key of someone who left is worth nothing.
pub fn setMembers(self: *RtcKeys, ids: []const Text) error{OutOfMemory}!void {
    var index: usize = 0;
    next: while (index < self.members.count()) {
        const known = self.members.keys()[index];
        for (ids) |id| if (std.mem.eql(u8, id, known)) {
            index += 1;
            continue :next;
        };
        self.members.swapRemoveAt(index);
        gpa.free(known);
    }
    for (ids) |id| {
        if (self.members.contains(id)) continue;
        const copy = try gpa.dupe(u8, id);
        errdefer gpa.free(copy);
        try self.members.put(gpa, copy, .missing);
    }
}

/// Media of a member may only be shown with this. In an unencrypted room there are no keys to wait for.
pub fn canDecrypt(self: *const RtcKeys, encryption: Encryption, id: Text) bool {
    if (encryption == .none) return true;
    return frame_encryption_available and (self.members.get(id) orelse .missing) != .missing;
}
