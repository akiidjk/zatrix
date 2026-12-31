//! Turns the worker's notices into desktop notifications, as private as the settings ask, and shows
//! the notification mode of a room. One call to the OS runs at a time, off the UI thread.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const session_mod = @import("../session.zig");
const Notify = @import("../notify.zig");
const Notices = @import("../client/Notices.zig");
const PushRules = @import("../client/PushRules.zig");
const Settings = @import("Settings.zig");
const Avatars = @import("Avatars.zig");
const Notifications = @This();
/// Wipes freed memory, because the text may be decrypted.
const gpa = session_mod.zeroing_gpa;
const Text = []const u8;

const Mode = enum(usize) { generic = 0, names = 1, full = 2 };
/// Rooms of one batch that are notified one by one. More become one summary.
const max_rooms = 3;
const max_queued = 16;
/// How long a notification waits for the picture of its sender.
const picture_wait_ms = 1000;

const Job = struct {
    /// Empty for the summary.
    room_id: []u8,
    /// Null closes the notification of the room.
    text: ?struct {
        summary: []u8,
        body: []u8,
        sound: bool,
        /// Address of the picture, or empty.
        avatar: []u8,
        picture: ?Notify.Picture = null,
    } = null,
    waiting_since: ?std.Io.Timestamp = null,

    fn deinit(self: *Job) void {
        gpa.free(self.room_id);
        if (self.text) |text| {
            gpa.free(text.summary);
            gpa.free(text.body);
            gpa.free(text.avatar);
            if (text.picture) |picture| gpa.free(picture.rgba);
        }
        self.* = undefined;
    }
};

const Result = union(enum) { shown: u32, closed, failed };

/// Where a click leads.
pub const Target = union(enum) {
    room: []u8,
    /// The page with all of them, for the summary.
    page,
};

adapter: Notify = .unavailable,
/// Several accounts share the adapter: their owner hands each of them every event here, and stops it.
is_shared: bool = false,
events: Notify.Events = .{},
/// The last notification could not be shown.
failed: bool = false,
queue: std.ArrayList(Job) = .empty,
running: ?struct { job: Job, future: std.Io.Future(Result) } = null,
done: std.atomic.Value(bool) = .init(false),
/// Notification of each room that has one, and of the summary under an empty key. Nothing else knows
/// which room an ID stands for, so a click leads only where this account was notified.
ids: std.StringHashMapUnmanaged(Shown) = .empty,
/// The click that nobody followed yet. The latest one counts.
target: ?Target = null,
/// The room with a call that is notified now. Null once a message took its place.
ringing: ?[]u8 = null,
/// A click asks for the window.
wants_window: bool = false,

const Shown = struct {
    id: u32,
    /// Its account signed out, so it can only be closed.
    is_orphan: bool = false,
};

/// Waits for the call in flight, which is bounded by the timeout of the adapter.
fn finish(self: *Notifications, io: std.Io) void {
    const running = if (self.running) |*running| running else return;
    const result = running.future.await(io);
    var job = running.job;
    self.running = null;
    self.record(job.room_id, result);
    job.deinit();
}

pub fn deinit(self: *Notifications, io: std.Io) void {
    self.finish(io);
    if (!self.is_shared) self.adapter.stop(io);
    self.forgetTarget();
    for (self.queue.items) |*job| job.deinit();
    self.queue.deinit(gpa);
    var keys = self.ids.keyIterator();
    while (keys.next()) |key| gpa.free(key.*);
    self.ids.deinit(gpa);
    if (self.ringing) |old| gpa.free(old);
    self.* = .{ .adapter = self.adapter, .is_shared = self.is_shared };
}

fn nextEvent(self: *Notifications) ?Notify.Event {
    return if (self.is_shared) self.events.pop() else self.adapter.poll();
}

/// Consumes `notices`. `visible` is the room that the user looks at, at its latest message.
pub fn receive(self: *Notifications, notices: *Notices.List, settings: *const Settings, visible: ?Text) void {
    defer Notices.free(notices);
    var rooms: u32 = 0;
    var count: u32 = 0;
    var sound = false;
    for (notices.items) |notice| {
        if (notice.kind == .read) {
            self.close(notice.room_id);
        } else if (!isRoom(notice, visible)) {
            rooms += 1;
            count += notice.count;
            sound = sound or notice.sound;
        }
    }
    if (visible) |room_id| self.close(room_id);
    if (!settings.desktop_notifications or self.adapter.isAlwaysUnavailable()) return;
    // Dropping a notification under memory pressure loses nothing.
    if (rooms > max_rooms) {
        self.push("", gpa.dupe(u8, "Zatrix"), std.fmt.allocPrint(gpa, "{d} new messages in {d} rooms", .{ count, rooms }), "", sound and settings.notification_sounds) catch {};
        return;
    }
    const mode: Mode = @fromBackingInt(@intCast(@min(settings.notification_mode, 2)));
    for (notices.items) |notice| {
        if (notice.kind == .read or isRoom(notice, visible)) continue;
        self.push(notice.room_id, summaryText(notice, mode), bodyText(notice, mode), if (mode == .generic) "" else notice.avatar, notice.sound and settings.notification_sounds) catch {};
    }
}

fn isRoom(notice: Notices.Notice, room_id: ?Text) bool {
    return std.mem.eql(u8, room_id orelse return false, notice.room_id);
}

/// Generic mode reads nothing of a notice but the count.
fn summaryText(notice: Notices.Notice, mode: Mode) error{OutOfMemory}![]u8 {
    if (mode == .generic) return gpa.dupe(u8, "Zatrix");
    if (notice.kind == .invite) return gpa.dupe(u8, notice.room);
    // A direct chat has the name of the other person.
    if (std.mem.eql(u8, notice.sender, notice.room)) return gpa.dupe(u8, notice.sender);
    return std.fmt.allocPrint(gpa, "{s} ({s})", .{ notice.sender, notice.room });
}

fn bodyText(notice: Notices.Notice, mode: Mode) error{OutOfMemory}![]u8 {
    if (notice.kind == .invite) {
        if (mode == .generic) return gpa.dupe(u8, "New invite");
        return std.fmt.allocPrint(gpa, "{s} invited you", .{notice.sender});
    }
    if (mode == .generic) return gpa.dupe(u8, if (notice.count == 1) "New message" else "New messages");
    if (mode == .full and notice.body.len > 0) {
        if (notice.count == 1) return gpa.dupe(u8, notice.body);
        return std.fmt.allocPrint(gpa, "{s} (+{d} more)", .{ notice.body, notice.count - 1 });
    }
    if (notice.count == 1) return gpa.dupe(u8, "New message");
    return std.fmt.allocPrint(gpa, "{d} new messages", .{notice.count});
}

/// Takes ownership of the texts.
fn push(self: *Notifications, room_id: Text, summary: error{OutOfMemory}![]u8, body: error{OutOfMemory}![]u8, avatar: Text, sound: bool) !void {
    errdefer {
        if (summary) |text| gpa.free(text) else |_| {}
        if (body) |text| gpa.free(text) else |_| {}
    }
    const title = try summary;
    const line = try body;
    if (std.mem.eql(u8, self.ringing orelse "", room_id)) self.forgetRinging();
    // Only the newest text of a room counts.
    self.unqueue(room_id);
    if (self.queue.items.len == max_queued) {
        var oldest = self.queue.orderedRemove(0);
        oldest.deinit();
    }
    try self.queue.ensureUnusedCapacity(gpa, 1);
    const url = try gpa.dupe(u8, avatar);
    errdefer gpa.free(url);
    self.queue.appendAssumeCapacity(.{ .room_id = try gpa.dupe(u8, room_id), .text = .{ .summary = title, .body = line, .sound = sound, .avatar = url } });
}

fn unqueue(self: *Notifications, room_id: Text) void {
    var index: usize = 0;
    while (index < self.queue.items.len) {
        if (std.mem.eql(u8, self.queue.items[index].room_id, room_id)) {
            var job = self.queue.orderedRemove(index);
            job.deinit();
        } else index += 1;
    }
}

pub const Call = struct { room_id: Text, room: Text, caller: Text, is_video: bool, sound: bool };

/// Call it once when a call starts to ring behind the window, and `stopRinging` once it is over. Like a
/// message, it names nobody unless the user chose so.
pub fn ring(self: *Notifications, settings: *const Settings, call: Call) void {
    self.stopRinging();
    if (!settings.desktop_notifications or self.adapter.isAlwaysUnavailable()) return;
    const is_generic = settings.notification_mode == 0;
    const kind: Text = if (call.is_video) "video call" else "voice call";
    const body = if (is_generic) gpa.dupe(u8, "Incoming call") else std.fmt.allocPrint(gpa, "Incoming {s} from {s}", .{ kind, call.caller });
    self.push(call.room_id, gpa.dupe(u8, if (is_generic) "Zatrix" else call.room), body, "", call.sound) catch return;
    self.ringing = gpa.dupe(u8, call.room_id) catch null;
}

pub fn stopRinging(self: *Notifications) void {
    const room_id = self.ringing orelse return;
    self.close(room_id);
    self.forgetRinging();
}

fn forgetRinging(self: *Notifications) void {
    if (self.ringing) |old| gpa.free(old);
    self.ringing = null;
}

/// Closes the notification of a room that was read.
fn close(self: *Notifications, room_id: Text) void {
    self.unqueue(room_id);
    const is_running = if (self.running) |running| std.mem.eql(u8, running.job.room_id, room_id) else false;
    if (!is_running and !self.ids.contains(room_id)) return;
    self.queue.ensureUnusedCapacity(gpa, 1) catch return;
    self.queue.appendAssumeCapacity(.{ .room_id = gpa.dupe(u8, room_id) catch return });
}

/// Queues the closing of every notification of the account that signs out. Afterwards no thread
/// uses `self`, so it can be moved.
pub fn signOut(self: *Notifications, io: std.Io) void {
    self.finish(io);
    while (self.nextEvent()) |_| {}
    self.forgetTarget();
    self.wants_window = false;
    self.forgetRinging();
    for (self.queue.items) |*job| job.deinit();
    self.queue.clearRetainingCapacity();
    var entries = self.ids.iterator();
    while (entries.next()) |entry| {
        entry.value_ptr.is_orphan = true;
        self.close(entry.key_ptr.*);
    }
}

pub fn forgetTarget(self: *Notifications) void {
    if (self.target) |target| if (target == .room) gpa.free(target.room);
    self.target = null;
}

/// Records the finished call and what the system reported. False while a call runs, as an event can be
/// about the notification that it shows.
pub fn settle(self: *Notifications, io: std.Io) bool {
    if (self.running != null and !self.done.load(.acquire)) return false;
    self.finish(io);
    while (self.nextEvent()) |event| self.take(event);
    return true;
}

/// Whether a click asked for the window since the last call. Null if that is not known yet, as in `settle`.
pub fn takeWindowWish(self: *Notifications, io: std.Io) ?bool {
    if (!self.settle(io)) return null;
    defer self.wants_window = false;
    return self.wants_window;
}

fn take(self: *Notifications, event: Notify.Event) void {
    const id = switch (event) {
        .reset => {
            var keys = self.ids.keyIterator();
            while (keys.next()) |key| gpa.free(key.*);
            return self.ids.clearRetainingCapacity();
        },
        .activated, .closed => |id| id,
    };
    var entries = self.ids.iterator();
    const entry = while (entries.next()) |entry| {
        if (entry.value_ptr.id == id) break entry;
    } else return;
    const room_id = entry.key_ptr.*;
    if (event == .closed) {
        self.ids.removeByPtr(entry.key_ptr);
        return gpa.free(room_id);
    }
    if (entry.value_ptr.is_orphan) return;
    self.forgetTarget();
    self.target = if (room_id.len == 0) .page else .{ .room = gpa.dupe(u8, room_id) catch return };
    self.wants_window = true;
    // Not every system takes it away.
    self.close(room_id);
}

pub fn isBusy(self: *const Notifications) bool {
    return self.running != null or self.queue.items.len > 0;
}

/// Records the finished call and starts the next one. Call it each frame, also after `receive`: a window
/// that nobody looks at may draw no other frame for a while.
pub fn pump(self: *Notifications, io: std.Io, avatars: ?*Avatars) void {
    if (!self.settle(io)) return;
    while (self.queue.items.len > 0) {
        if (avatars) |pictures| if (!addPicture(&self.queue.items[0], io, pictures)) return;
        var job = self.queue.orderedRemove(0);
        const id: ?u32 = if (self.ids.get(job.room_id)) |shown| shown.id else null;
        if (job.text == null and id == null) {
            job.deinit();
            continue;
        }
        self.done.store(false, .monotonic);
        const future = io.concurrent(run, .{ self, io, job, id orelse 0 }) catch {
            self.failed = true;
            job.deinit();
            continue;
        };
        self.running = .{ .job = job, .future = future };
        return;
    }
}

/// False while the picture is on its way.
fn addPicture(job: *Job, io: std.Io, avatars: *Avatars) bool {
    const text = if (job.text) |*text| text else return true;
    if (text.avatar.len == 0 or text.picture != null) return true;
    switch (avatars.fetch(text.avatar)) {
        .none => {},
        .loading => {
            const now = std.Io.Timestamp.now(io, .awake);
            const since = job.waiting_since orelse now;
            job.waiting_since = since;
            return since.durationTo(now).toMilliseconds() >= picture_wait_ms;
        },
        .ready => |entry| {
            const rgba = gpa.dupe(u8, entry.bytes) catch return true;
            var i: usize = 0;
            while (i + 4 <= rgba.len) : (i += 4) {
                std.mem.swap(u8, &rgba[i], &rgba[i + 2]);
                // The cache has the colors multiplied by the alpha, and the system expects them plain.
                const alpha: u32 = rgba[i + 3];
                if (alpha != 0 and alpha != 255) for (rgba[i..][0..3]) |*color| {
                    color.* = @intCast(@min(255, @as(u32, color.*) * 255 / alpha));
                };
            }
            text.picture = .{ .rgba = rgba, .width = entry.width, .height = entry.height };
        },
    }
    return true;
}

fn run(self: *Notifications, io: std.Io, job: Job, id: u32) Result {
    defer self.done.store(true, .release);
    const text = job.text orelse {
        // The server may have dropped it already.
        self.adapter.close(io, id) catch {};
        return .closed;
    };
    const shown = self.adapter.show(io, .{ .summary = text.summary, .body = text.body, .replaces = id, .sound = text.sound, .picture = text.picture }) catch return .failed;
    return .{ .shown = shown };
}

fn record(self: *Notifications, room_id: Text, result: Result) void {
    switch (result) {
        .shown => |id| {
            self.failed = false;
            if (self.ids.getPtr(room_id)) |slot| {
                slot.* = .{ .id = id };
                return;
            }
            const key = gpa.dupe(u8, room_id) catch return;
            self.ids.put(gpa, key, .{ .id = id }) catch gpa.free(key);
        },
        .closed => if (self.ids.fetchRemove(room_id)) |old| gpa.free(old.key),
        .failed => self.failed = true,
    }
}

pub fn modeLabel(sys: design.System, mode: PushRules.Mode) Text {
    return switch (mode) {
        .default => sys.t("Default"),
        .all => sys.t("All messages"),
        .mentions => sys.t("Mentions only"),
        .mute => sys.t("Muted"),
    };
}

/// Returns the mode that the user picked.
pub fn roomModeView(c: *ui.Context, sys: design.System, current: PushRules.Mode) ?PushRules.Mode {
    var picked: ?PushRules.Mode = null;
    const tk = sys.tokens;
    design.sectionTitle(c, sys, sys.t("Notifications"));
    const modes = std.enums.values(PushRules.Mode);
    const grid = ui.div(c).column().wFull().gap(8);
    defer grid.end();
    for (0..modes.len / 2) |line| {
        const row = ui.div(c).row().wFull().gap(8);
        defer row.end();
        for (modes[line * 2 ..][0..2]) |mode| {
            const selected = mode == current;
            ui.key(c, c.print("mode:{t}", .{mode}));
            const box = ui.div(c).row().w(0).grow().minW(0).h(36).px(10).gap(6).itemsCenter().rounded(sys.radius).bg(if (selected) tk.surface_high else tk.surface).border(if (selected) tk.outline else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
            defer box.end();
            const label = modeLabel(sys, mode);
            ui.access.describe(c, box.index, .{ .role = .button, .label = label, .selected = selected });
            const words = ui.div(c).row().grow().minW(0);
            ui.text(c, label, .{ .size = sys.size(.label), .weight = if (selected) .semibold else .medium, .truncate = .ellipsis });
            words.end();
            // A mark beside the color names the current mode.
            if (selected) ui.text(c, "✓", .{ .size = sys.size(.label), .weight = .bold, .color = sys.theme.accent });
            if (c.interact(box.index, .{ .focusable = true }).clicked and !selected) picked = mode;
        }
    }
    return picked;
}
