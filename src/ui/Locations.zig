//! Places in the conversation: the card of a shared or live position, the dialog that shares one, and
//! the line over the composer while the user shares live.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const Echoes = @import("Echoes.zig");
const MessageActions = @import("MessageActions.zig");
const MessageText = @import("MessageText.zig");
const Client = Inbox.Locations;
const Locations = @This();
const Text = []const u8;

const What = enum { place, position, live };
const durations_ms = [_]i64{ 15 * std.time.ms_per_min, std.time.ms_per_hour, 8 * std.time.ms_per_hour };

/// Owns the strings of `open` and `started`.
arena: std.heap.ArenaAllocator = .init(@import("../session.zig").zeroing_gpa),
open: ?struct {
    room: Text,
    /// The own live share that gets a new position. Null to share a place.
    update: ?Text = null,
} = null,
point: ui.TextBuffer = .{},
description: ui.TextBuffer = .{},
what: usize = 0,
duration: usize = 0,
/// The share that a failed try left without a position, and its duration.
started: ?Client.Started = null,
sending: ?u64 = null,
failure: ?Inbox.Action.Failure.Kind = null,
/// Of the last request, and what it said. The same request again keeps its ID, so the server cannot
/// get it twice.
transaction_id: [32]u8 = @splat('0'),
sent_hash: ?u64 = null,
/// The request that ends the live share.
stopping: ?u64 = null,

pub fn deinit(self: *Locations) void {
    for (self.buffers()) |buffer| buffer.deinit();
    self.arena.deinit();
}

pub fn buffers(self: *Locations) [2]*ui.TextBuffer {
    return .{ &self.point, &self.description };
}

pub fn close(self: *Locations) void {
    self.open = null;
    for (self.buffers()) |buffer| buffer.set("");
    self.what = 0;
    self.duration = 0;
    self.started = null;
    self.sending = null;
    self.failure = null;
    self.sent_hash = null;
    _ = self.arena.reset(.free_all);
}

/// `typed` is what the user wrote already, coordinates with or without a description.
pub fn create(self: *Locations, c: *ui.Context, room: Text, typed: Text) void {
    // It may live in what `close` frees.
    const text = c.print("{s}", .{typed});
    self.close();
    self.open = .{ .room = self.arena.allocator().dupe(u8, room) catch return };
    if (Client.parseTyped(text)) |found| {
        self.point.set(text[0 .. text.len - found.rest.len]);
        self.description.set(found.rest);
    } else self.point.set(text);
    self.point.focus();
    c.changed = true;
}

pub fn update(self: *Locations, c: *ui.Context, room: Text, share: Text) void {
    self.close();
    const a = self.arena.allocator();
    self.open = .{ .room = a.dupe(u8, room) catch return, .update = a.dupe(u8, share) catch return };
    self.point.focus();
    c.changed = true;
}

/// Takes the answer to a request of the dialog. False if it is about something else.
pub fn complete(self: *Locations, action: *const Inbox.Action) bool {
    if (self.sending == null or self.sending.? != action.id) return false;
    self.sending = null;
    if (action.outcome.? != .failed) {
        self.close();
        return true;
    }
    self.failure = action.outcome.?.failed.kind;
    self.started = null;
    // One that is over is not tried again.
    if (action.request == .start_live_location and self.failure != .share_over) if (action.request.start_live_location.started) |started| {
        self.started = Inbox.Action.clone(self.arena.allocator(), started) catch null;
    };
    return true;
}

pub const Env = struct { io: std.Io, worker: *Inbox.Worker };

pub fn view(self: *Locations, c: *ui.Context, sys: design.System, env: Env) void {
    const open = self.open orelse return;
    const busy = self.sending != null;
    const what: What = if (open.update != null) .live else @fromBackingInt(@as(@typeInfo(What).@"enum".tag_type, @intCast(self.what)));
    const goal = if (open.update != null) sys.t("update your live location") else if (what == .live) sys.t("share your live location") else sys.t("share the location");
    var dialog = Dialog.begin(c, sys, .{
        .key = "location-form",
        .title = if (open.update != null) sys.t("Update live location") else sys.t("Share location"),
        .size = .medium,
        .busy = busy,
        .failure = if (self.failure) |kind| if (kind == .share_over) sys.t("This share is over. Start a new one to go on.") else sys.fmt(c, "Could not {s}: {s}. Try again.", .{ goal, sys.tr(kind.text()) }) else null,
    });
    defer dialog.end();
    if (open.update == null) _ = design.segmented(c, sys, &.{ sys.t("A place"), sys.t("My position"), sys.t("My live position") }, &self.what);
    const is_wrong = trimmed(&self.point).len > 0 and Client.parsePoint(trimmed(&self.point)) == null;
    var entered = Dialog.field(c, sys, &self.point, sys.t("Coordinates"), "45.4642, 9.19", if (is_wrong) sys.t("Write latitude and longitude in degrees with a decimal point, like 45.4642, 9.19.") else null);
    say(c, sys, sys.t("Zatrix does not read the position of this device. Copy the coordinates from a map."));
    if (what != .live) {
        if (Dialog.field(c, sys, &self.description, sys.t("Description (optional)"), "", if (isTooLong(self)) sys.t("This description is too long.") else null)) entered = true;
    } else {
        if (open.update == null) {
            const group = ui.div(c).column().wFull().gap(6);
            defer group.end();
            ui.text(c, sys.t("Share for"), .{ .size = sys.size(.label), .weight = .medium, .color = sys.tokens.on_surface_variant });
            ui.key(c, "location-duration");
            _ = design.segmented(c, sys, &.{ sys.t("15 minutes"), sys.t("1 hour"), sys.t("8 hours") }, &self.duration);
        }
        say(c, sys, sys.t("Everyone in the room sees each position that you share. It changes only when you update it. What you shared stays in the history of the room, also after you stop or the time is over."));
        say(c, sys, sys.t("Your homeserver always sees that you share and for how long. Only in an encrypted room it does not see where."));
    }
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    // The fields can move their text while they are drawn, so it is read only here.
    const point = Client.parsePoint(trimmed(&self.point));
    const valid = point != null and (what == .live or !isTooLong(self));
    const label: Text = if (busy) sys.t("Sending…") else if (open.update != null) sys.t("Update") else if (what == .live) sys.t("Start sharing") else sys.t("Share");
    const pressed = ui.button(c, label, .{ .variant = .primary, .size = sys.size(.body), .focusable = true, .disabled = !valid or busy }).clicked;
    if (dialog.closed) {
        self.close();
        c.changed = true;
    } else if (valid and !busy and (pressed or entered)) self.submit(c, env, what, point.?, trimmed(&self.description)) catch {
        self.failure = .internal;
    };
}

/// Valid until the buffer changes.
fn trimmed(buffer: *ui.TextBuffer) Text {
    return std.mem.trim(u8, buffer.text(), " \t\r\n");
}

fn isTooLong(self: *Locations) bool {
    return trimmed(&self.description).len > Client.max_description;
}

fn say(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
}

fn submit(self: *Locations, c: *ui.Context, env: Env, what: What, point: Client.Point, description: Text) !void {
    const open = self.open.?;
    const timeout_ms = durations_ms[self.duration];
    const said = c.print("{t}:{d}:{s}:{s}", .{ what, timeout_ms, try point.uri(c.alloc()), description });
    const hash = std.hash.Wyhash.hash(0, said);
    if (self.sent_hash != hash) self.transaction_id = matrix.send.newTransactionId(env.io);
    self.sent_hash = hash;
    const ts: i64 = @intCast(Echoes.nowMs(env.io));
    self.sending = env.worker.submit(if (what == .live and open.update == null) .{ .start_live_location = .{
        .room_id = open.room,
        .timeout_ms = timeout_ms,
        .point = point,
        .ts = ts,
        .transaction_id = self.transaction_id,
        .started = if (self.started) |started| if (started.timeout_ms == timeout_ms) started else null else null,
    } } else .{ .send_relation = .{
        .room_id = open.room,
        .kind = if (open.update) |share|
            .{ .position = .{ .share = share, .point = point, .ts = ts } }
        else
            .{ .location = .{ .point = point, .description = if (description.len > 0) description else null, .asset = if (what == .place) .pin else .self, .ts = ts } },
        .transaction_id = self.transaction_id,
    } });
    self.failure = if (self.sending == null) .internal else null;
    c.changed = true;
}

/// The place under or instead of the text of its message. `actions` is null in a preview.
pub fn card(c: *ui.Context, sys: design.System, m: Inbox.Message, location: Client.Location, actions: ?*MessageActions) void {
    const tk = sys.tokens;
    const env = if (actions) |a| a.env else null;
    const now: i64 = if (env) |e| @intCast(Echoes.nowMs(e.io)) else std.math.maxInt(i64);
    const is_live = location.isLive(now);
    if (is_live) wakeAt(c, location.live.?.until, now);
    const coordinates: ?Text = if (location.point) |point| point.coordinates(c.alloc()) catch null else null;
    const title = if (location.live != null)
        (if (is_live) sys.t("Live location") else sys.t("Live location ended"))
    else switch (location.asset) {
        .self => sys.t("Position of the sender"),
        .pin => sys.t("Marked place"),
        .other => sys.t("Location"),
    };
    ui.key(c, "location");
    const box = ui.div(c).column().wFull().maxW(420).p(12).gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .list, .label = c.print("{s}: {s}", .{ title, coordinates orelse sys.t("No position yet") }) });
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(4);
        defer head.end();
        design.icon(c, .map_pin, 16, if (is_live) sys.theme.text else tk.on_surface_variant);
        if (location.live) |live| {
            design.statusChip(c, sys, title, if (is_live) .info else .neutral);
            if (is_live) ui.text(c, sys.fmt(c, "Until {s}", .{sys.chat.clock.at(c, @intCast(@max(0, live.until)))}), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        } else ui.text(c, title, .{ .size = sys.size(.label), .weight = .medium, .color = tk.on_surface_variant });
    }
    if (location.description) |text| ui.text(c, text, .{ .size = sys.size(.message), .weight = .semibold, .wrap = true });
    ui.text(c, coordinates orelse sys.t("No position yet"), .{ .size = sys.size(.body), .color = if (coordinates == null) tk.on_surface_variant else null, .wrap = true });
    if (location.point) |point| if (point.accuracy) |meters| {
        ui.text(c, sys.fmt(c, "Accurate to {d} m", .{@as(u64, @trunc(@ceil(meters)))}), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    };
    if (location.live != null) if (location.ts) |ts| {
        ui.text(c, sys.fmt(c, "Updated {s}", .{sys.chat.clock.at(c, @intCast(@max(0, ts)))}), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    };
    const is_own = is_live and env != null and std.mem.eql(u8, m.sender, env.?.me) and m.isStored();
    if (coordinates == null and !is_own) return;
    const foot = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(4);
    defer foot.end();
    if (location.point) |point| {
        if (ui.button(c, sys.t("Copy coordinates"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) c.clipboard.write(c.clipboard.ctx, coordinates.?);
        // The address has nothing but digits from the message.
        if (ui.button(c, sys.t("Open in map"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
            if (point.mapUrl(c.alloc())) |url| _ = MessageText.open_url(url) else |_| {}
        }
    }
    if (!is_own) return;
    if (env.?.can_send and ui.button(c, sys.t("Update position"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) actions.?.ask(.update_share, m);
    if (ui.button(c, sys.t("Stop sharing"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) actions.?.ask(.stop_share, m);
}

/// Nothing else draws a frame while the window is idle.
fn wakeAt(c: *ui.Context, until: i64, now: i64) void {
    c.frameIn(@as(f32, @floatFromInt(@min(until - now, std.time.ms_per_day))) / 1000 + 0.1);
}

pub fn ownShare(shares: []const Client.Share, me: Text, now: i64) ?Client.Share {
    for (shares) |share| if (share.isLive(now) and std.mem.eql(u8, share.user_id, me)) return share;
    return null;
}

/// The line that says that the user shares live, also from another device. True to stop.
pub fn banner(self: *Locations, c: *ui.Context, sys: design.System, room: Inbox.Room, me: Text, io: std.Io) bool {
    const now: i64 = @intCast(Echoes.nowMs(io));
    const share = ownShare(room.shares, me, now) orelse return false;
    wakeAt(c, share.until.?, now);
    const tk = sys.tokens;
    ui.key(c, "live-share");
    const row = ui.div(c).row().wFull().px(8).py(4).itemsCenter().gap(8).rounded(design.radii.sm).bg(tk.surface).border(tk.outline_variant).borderW(1);
    defer row.end();
    design.icon(c, .map_pin, 14, sys.theme.text);
    const words = ui.div(c).row().w(0).grow().clip();
    ui.text(c, sys.fmt(c, "You share your live location until {s}", .{sys.chat.clock.at(c, @intCast(share.until.?))}), .{ .size = sys.size(.caption), .weight = .semibold, .truncate = .ellipsis });
    words.end();
    if (ui.button(c, sys.t("Update position"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) self.update(c, room.id, share.event_id);
    return ui.button(c, sys.t("Stop sharing"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true, .disabled = self.stopping != null }).clicked and self.stopping == null;
}
