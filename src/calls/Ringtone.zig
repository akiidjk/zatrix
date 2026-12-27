//! Whether something should ring right now. The sound itself comes from `hook`: without one, as in the
//! tests, nothing is heard. It never rings longer than `DirectCall`, which bounds every invite.
const DirectCall = @import("DirectCall.zig");
const Ringtone = @This();

pub const Hook = struct {
    ctx: ?*anyopaque = null,
    /// Starts, or stops with `.none`.
    play: *const fn (?*anyopaque, DirectCall.Ring) void,
};

hook: ?Hook = null,
/// The choice of the user.
enabled: bool = true,
ring: DirectCall.Ring = .none,
/// The user silenced this call, or its room.
is_silenced: bool = false,
playing: DirectCall.Ring = .none,

/// A new ring starts loud again.
pub fn set(self: *Ringtone, ring: DirectCall.Ring) void {
    if (ring != self.ring) self.is_silenced = false;
    self.ring = ring;
    self.settle();
}

pub fn silence(self: *Ringtone) void {
    self.is_silenced = true;
    self.settle();
}

pub fn isAudible(self: *const Ringtone) bool {
    return self.enabled and !self.is_silenced and self.ring != .none;
}

/// After a change of `enabled`.
pub fn settle(self: *Ringtone) void {
    const wanted: DirectCall.Ring = if (self.isAudible()) self.ring else .none;
    if (wanted == self.playing) return;
    self.playing = wanted;
    if (self.hook) |hook| hook.play(hook.ctx, wanted);
}
