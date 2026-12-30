//! Carries changes of the roles of a Space to the rooms that follow them, one request after another. It goes
//! on when the settings are closed, waits when the server asks for it, and keeps what failed for a retry.
const std = @import("std");
const Inbox = @import("../Inbox.zig");
const RoleCascade = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

const Job = struct {
    /// Owns the request, which is never sent under its ID.
    action: Inbox.Action,
    space: u64,
    /// The change in the Space itself, while that is not done. Without it, no room changes either.
    after: ?u64,
    failure: ?Inbox.Action.Failure.Kind = null,

    pub fn room(self: *const Job) Text {
        return switch (self.action.request) {
            inline .set_role, .describe_role, .forget_role, .follow_space_roles => |request| request.room_id,
            else => unreachable,
        };
    }
};

waiting: std.ArrayList(Job) = .empty,
/// In the order they were asked for.
failed: std.ArrayList(Job) = .empty,
/// The request for the first of `waiting`.
running: ?u64 = null,
/// Asked for by the server, and counted from the next frame.
delay_ms: u64 = 0,
not_before_ms: u64 = 0,
generation: u64 = 0,

pub fn deinit(self: *RoleCascade) void {
    self.clear();
    self.waiting.deinit(gpa);
    self.failed.deinit(gpa);
}

fn clear(self: *RoleCascade) void {
    for ([_]*std.ArrayList(Job){ &self.waiting, &self.failed }) |list| {
        for (list.items) |*job| job.action.deinit();
        list.clearRetainingCapacity();
    }
    self.running = null;
    self.delay_ms = 0;
    self.not_before_ms = 0;
}

/// False without memory for it.
pub fn add(self: *RoleCascade, generation: u64, space: Text, after: ?u64, request: Inbox.Action.Request) bool {
    if (generation != self.generation) self.clear();
    self.generation = generation;
    var action = Inbox.Action.init(0, request) catch return false;
    self.waiting.append(gpa, .{ .action = action, .space = std.hash.Wyhash.hash(0, space), .after = after }) catch {
        action.deinit();
        return false;
    };
    return true;
}

/// The change in the Space is done, so the rooms can have it.
pub fn release(self: *RoleCascade, id: u64) void {
    for (self.waiting.items) |*job| if (job.after == id) {
        job.after = null;
    };
}

/// The change in the Space will not happen.
pub fn forget(self: *RoleCascade, id: u64) void {
    var index = self.waiting.items.len;
    while (index > 0) {
        index -= 1;
        if (self.waiting.items[index].after == id) self.removeAt(&self.waiting, index);
    }
}

fn removeAt(_: *RoleCascade, list: *std.ArrayList(Job), index: usize) void {
    var job = list.orderedRemove(index);
    job.action.deinit();
}

/// Sends the next request. Returns when to ask again, if that is a matter of time.
pub fn run(self: *RoleCascade, worker: *Inbox.Worker, generation: u64, now_ms: u64) ?u64 {
    if (generation != self.generation) self.clear();
    if (self.delay_ms > 0) {
        self.not_before_ms = now_ms +| self.delay_ms;
        self.delay_ms = 0;
    }
    while (self.running == null and self.waiting.items.len > 0) {
        const job = &self.waiting.items[0];
        if (job.after != null) return null;
        if (now_ms < self.not_before_ms) return self.not_before_ms;
        // A later change must not overtake one that failed in the same room.
        const is_behind = for (self.failed.items) |*old| {
            if (std.mem.eql(u8, old.room(), job.room())) break true;
        } else false;
        if (!is_behind) self.running = worker.submit(job.action.request);
        if (self.running == null) self.fail(if (is_behind) .canceled else .offline);
    }
    return null;
}

fn fail(self: *RoleCascade, kind: Inbox.Action.Failure.Kind) void {
    var job = self.waiting.orderedRemove(0);
    job.failure = kind;
    self.failed.append(gpa, job) catch job.action.deinit();
}

/// Takes the answer to a request of its own. False for any other, which the caller keeps.
pub fn complete(self: *RoleCascade, action: *Inbox.Action) bool {
    if (self.running == null or self.running.? != action.id) return false;
    self.running = null;
    switch (action.outcome.?) {
        .failed => |failure| if (failure.kind == .rate_limited) {
            self.delay_ms = @max(1, failure.retry_after_ms orelse 5000);
        } else self.fail(failure.kind),
        else => self.removeAt(&self.waiting, 0),
    }
    action.deinit();
    return true;
}

/// How many changes of the Space are on their way.
pub fn countWaiting(self: *const RoleCascade, space: Text) usize {
    const hash = std.hash.Wyhash.hash(0, space);
    var count: usize = 0;
    for (self.waiting.items) |job| count += @intFromBool(job.space == hash and job.after == null);
    return count;
}

/// What failed goes before what waits, in its old order.
pub fn retry(self: *RoleCascade) void {
    const at = @intFromBool(self.running != null);
    self.waiting.insertSlice(gpa, at, self.failed.items) catch return;
    self.failed.clearRetainingCapacity();
}

pub fn dismiss(self: *RoleCascade) void {
    while (self.failed.items.len > 0) self.removeAt(&self.failed, self.failed.items.len - 1);
}
