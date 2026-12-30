//! An allocator that wipes what it frees, for everything that a token or an address passes through.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Wiping = @This();

child: Allocator,

pub fn allocator(self: *Wiping) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free } };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
    const self: *Wiping = @ptrCast(@alignCast(ctx));
    return self.child.rawAlloc(len, alignment, ret);
}

// Shrinking would leave the tail behind, so callers have to copy and free.
fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
    const self: *Wiping = @ptrCast(@alignCast(ctx));
    return len >= memory.len and self.child.rawResize(memory, alignment, len, ret);
}

fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
    const self: *Wiping = @ptrCast(@alignCast(ctx));
    std.crypto.secureZero(u8, memory);
    self.child.rawFree(memory, alignment, ret);
}
