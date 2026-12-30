//! Passes the pictures of one video track from one writer to one reader, which may be processes that
//! share the memory. A reader that is late gets the newest picture, and the ones before it are gone.
//!
//! The memory is `[slot_count]Slot`, then the pixels of each slot. Zatrix reads with this file and
//! `RtcHelperHost.zig` writes with it. The reader does not trust what the writer put into a slot.
const std = @import("std");
const FrameMailbox = @This();

/// One that is drawn, one that is ready and one that is written.
pub const slot_count = 3;
pub const max_side = 4096;
pub const alignment = 64;

/// The memory that Zatrix shares with a media helper has this many mailboxes. The low byte of a track ID
/// is the number of its mailbox. The grid shows up to 16 people, and there are shared screens.
pub const shared_count = 20;
/// Of a picture of 1920 x 1080. Memory that is never written costs nothing.
pub const shared_capacity = 1920 * 1080 * 4;
const shared_stride = std.mem.alignForward(usize, sizeFor(shared_capacity), 64 * 1024);
pub const shared_len = shared_count * shared_stride;

pub const State = enum(u32) { free, writing, ready, leased, _ };

pub const Slot = extern struct {
    state: std.atomic.Value(u32),
    width: u32,
    height: u32,
    /// Bytes per row.
    stride: u32,
    /// Counts the pictures of the track from 1.
    generation: u64,
    /// Whose picture it is, as mailboxes are used again.
    track: u64,
    reserved: [32]u8,
};

comptime {
    std.debug.assert(@sizeOf(Slot) == alignment);
}

memory: []align(alignment) u8,
/// Of one slot.
capacity: usize,
/// Of the last picture that the writer published.
written: u64 = 0,
/// Of the last picture that the reader got.
read: u64 = 0,

/// A BGRA picture that stays as it is until `release`.
pub const FrameLease = struct {
    width: u32,
    height: u32,
    /// Bytes per row, at least `width * 4`.
    stride: u32,
    generation: u64,
    bgra: []const u8,
    slot: *Slot,

    pub fn release(self: *FrameLease) void {
        _ = self.slot.state.cmpxchgStrong(raw(.leased), raw(.free), .acq_rel, .monotonic);
        self.* = undefined;
    }
};

fn raw(state: State) u32 {
    return @backingInt(state);
}

/// How much memory pictures of up to `capacity` bytes need.
pub fn sizeFor(capacity: usize) usize {
    return slot_count * (@sizeOf(Slot) + std.mem.alignForward(usize, capacity, alignment));
}

/// `memory` has to be zeroed, or used by another mailbox of the same size.
pub fn init(memory: []align(alignment) u8, capacity: usize) FrameMailbox {
    std.debug.assert(memory.len >= sizeFor(capacity));
    return .{ .memory = memory, .capacity = capacity };
}

/// All mailboxes of the shared memory.
pub fn initShared(memory: *align(alignment) [shared_len]u8) [shared_count]FrameMailbox {
    var all: [shared_count]FrameMailbox = undefined;
    for (&all, 0..) |*mailbox, index| {
        mailbox.* = .init(@alignCast(memory[index * shared_stride ..][0..shared_stride]), shared_capacity);
    }
    return all;
}

fn slots(self: *const FrameMailbox) *[slot_count]Slot {
    return @ptrCast(self.memory.ptr);
}

fn pixels(self: *const FrameMailbox, index: usize) []u8 {
    const start = slot_count * @sizeOf(Slot) + index * std.mem.alignForward(usize, self.capacity, alignment);
    return self.memory[start..][0..self.capacity];
}

/// The bytes of a picture, or null if it is not one that fits.
pub fn sizeOf(width: u32, height: u32, stride: u32, capacity: usize) ?usize {
    if (width == 0 or height == 0 or width > max_side or height > max_side) return null;
    if (stride % 4 != 0 or stride < width * 4) return null;
    const size = std.math.mul(usize, stride, height) catch return null;
    return if (size <= capacity) size else null;
}

pub const Reservation = struct {
    pixels: []u8,
    index: usize,
};

/// Room for one picture, which `commit` publishes. Null drops it: it does not fit, or the reader holds
/// too much.
pub fn reserve(self: *FrameMailbox, track: u64, width: u32, height: u32, stride: u32) ?Reservation {
    const size = sizeOf(width, height, stride, self.capacity) orelse return null;
    const index = self.claim() orelse return null;
    const slot = &self.slots()[index];
    slot.width = width;
    slot.height = height;
    slot.stride = stride;
    slot.track = track;
    return .{ .pixels = self.pixels(index)[0..size], .index = index };
}

/// A free slot, or else the oldest one that nobody looked at.
fn claim(self: *FrameMailbox) ?usize {
    for (self.slots(), 0..) |*slot, index| {
        if (slot.state.cmpxchgStrong(raw(.free), raw(.writing), .acq_rel, .monotonic) == null) return index;
    }
    var oldest: ?usize = null;
    for (self.slots(), 0..) |*slot, index| {
        if (slot.state.load(.acquire) != raw(.ready)) continue;
        if (oldest == null or slot.generation < self.slots()[oldest.?].generation) oldest = index;
    }
    const index = oldest orelse return null;
    return if (self.slots()[index].state.cmpxchgStrong(raw(.ready), raw(.writing), .acq_rel, .monotonic) == null) index else null;
}

pub fn commit(self: *FrameMailbox, reservation: Reservation) u64 {
    self.written += 1;
    const slot = &self.slots()[reservation.index];
    slot.generation = self.written;
    slot.state.store(raw(.ready), .release);
    return self.written;
}

/// Whether the reader has yet to take a picture from before the last one, and so will find that too.
pub fn hasOlder(self: *const FrameMailbox) bool {
    for (self.slots()) |*slot| {
        if (slot.state.load(.acquire) == raw(.ready) and slot.generation < self.written) return true;
    }
    return false;
}

/// The newest picture of the track, unless the reader had it. What is older is dropped.
pub fn acquire(self: *FrameMailbox, track: u64) ?FrameLease {
    // A writer that takes the slot in between has a newer one soon.
    var newest: ?usize = null;
    var generation = self.read;
    for (self.slots(), 0..) |*slot, index| {
        if (slot.state.load(.acquire) != raw(.ready) or @as(*const volatile u64, &slot.track).* != track) continue;
        const found = @as(*const volatile u64, &slot.generation).*;
        if (found > generation) {
            newest = index;
            generation = found;
        }
    }
    const index = newest orelse return null;
    const slot = &self.slots()[index];
    if (slot.state.cmpxchgStrong(raw(.ready), raw(.leased), .acq_rel, .monotonic) != null) return null;
    // Read once: the other process may change them after the check.
    const header = @as(*const volatile Slot, slot);
    const width = header.width;
    const height = header.height;
    const stride = header.stride;
    generation = header.generation;
    // The writer took it in between, for another track.
    if (header.track != track) {
        slot.state.store(raw(.ready), .release);
        return null;
    }
    self.read = @max(self.read, generation);
    for (self.slots()) |*other| {
        if (other.state.load(.acquire) != raw(.ready)) continue;
        if (@as(*const volatile u64, &other.generation).* >= generation) continue;
        _ = other.state.cmpxchgStrong(raw(.ready), raw(.free), .acq_rel, .monotonic);
    }
    const size = sizeOf(width, height, stride, self.capacity) orelse {
        slot.state.store(raw(.free), .release);
        return null;
    };
    return .{ .width = width, .height = height, .stride = stride, .generation = generation, .bgra = self.pixels(index)[0..size], .slot = slot };
}

/// Forgets all pictures. Neither side may use the mailbox meanwhile.
pub fn wipe(self: *FrameMailbox) void {
    std.crypto.secureZero(u8, self.memory);
    self.read = 0;
    self.written = 0;
}
