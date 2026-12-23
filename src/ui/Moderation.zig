//! The moderation controls of the side panel: the selected member, banned and invited users, and
//! the room's name, topic and join rule. Nothing is echoed locally: the next sync delivers a change.
//! Names, topics and reasons are server text of strangers, drawn as bounded plain text.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Moderation = @This();
const Client = Inbox.Moderation;
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// What the current frame shows. Set before anything is drawn.
pub const Env = struct {
    worker: *Inbox.Worker,
    room: Text,
    /// Scopes text fields, so no undo history crosses sessions or rooms.
    generation: u64,
    seen_edit_ids: *std.AutoHashMapUnmanaged(u64, void),
};

/// Where a request was started, which is where its failure shows.
const Control = enum { member, bans, name, topic, join_rule };

const Op = struct {
    id: u64,
    control: Control,
    /// Hash of the user the request is about.
    target: u64 = 0,
    label: Text,
    failure: ?Inbox.Action.Failure.Kind = null,
    /// Kept for Retry.
    action: ?Inbox.Action = null,
};

const Confirm = enum { none, kick, ban, user, moderator, admin, public };

env: ?Env = null,
/// Selected member.
member: ?[]u8 = null,
bans_open: bool = false,
confirm: Confirm = .none,
editing: ?Control = null,
reason: ui.TextBuffer = .{},
name: ui.TextBuffer = .{},
topic: ui.TextBuffer = .{},
/// At most one request runs, and every button is off while it does.
op: ?Op = null,
/// Hash of the focus the worker was told last.
focused: u64 = 0,
notice: ?Text = null,

pub fn deinit(self: *Moderation) void {
    self.roomChanged();
    self.reason.deinit();
    self.name.deinit();
    self.topic.deinit();
}

/// Forgets everything about the room that was shown, so that a late answer is ignored.
pub fn roomChanged(self: *Moderation) void {
    self.env = null;
    self.select(null);
    self.bans_open = false;
    self.editing = null;
    self.name.set("");
    self.topic.set("");
    self.drop();
    self.focused = 0;
}

fn drop(self: *Moderation) void {
    if (self.op) |*op| if (op.action) |*action| action.deinit();
    self.op = null;
    self.notice = null;
}

fn select(self: *Moderation, user_id: ?Text) void {
    const next: ?[]u8 = if (user_id) |id| gpa.dupe(u8, id) catch return else null;
    if (self.member) |old| gpa.free(old);
    self.member = next;
    self.confirm = .none;
    self.reason.set("");
}

/// Selects a member, or closes the selected one.
pub fn toggle(self: *Moderation, user_id: Text) void {
    const open = if (self.member) |selected| std.mem.eql(u8, selected, user_id) else false;
    self.select(if (open) null else user_id);
}

/// Closes the innermost layer. False if there was none.
pub fn escape(self: *Moderation) bool {
    if (self.confirm != .none) self.confirm = .none else if (self.editing != null) self.editing = null else return false;
    return true;
}

/// Tells the worker what to check, when that changed.
pub fn focus(self: *Moderation, worker: *Inbox.Worker, room: Text) void {
    var hash: std.hash.Wyhash = .init(1);
    hash.update(room);
    hash.update(&.{ 0, @intFromBool(self.bans_open), @intFromBool(self.member != null) });
    hash.update(self.member orelse "");
    const next = hash.final();
    if (next == self.focused) return;
    if (worker.submit(.{ .focus_moderation = .{ .room_id = room, .user_id = self.member, .bans = self.bans_open } }) != null) self.focused = next;
}

/// The synced permissions of the shown room. Null until the worker checked it.
pub fn state(self: *const Moderation) ?*const Client.State {
    const env = self.env orelse return null;
    const found = &(env.worker.rooms.moderation orelse return null);
    return if (std.mem.eql(u8, found.room_id, env.room)) found else null;
}

/// Takes a completed moderation action. False for any other, which the caller keeps.
pub fn complete(self: *Moderation, action: *Inbox.Action) bool {
    switch (action.request) {
        .focus_moderation => {},
        .kick_user, .ban_user, .unban_user, .set_role, .set_room_name, .set_room_topic, .set_join_rule => {
            const outcome = action.outcome.?;
            if (self.op) |*op| if (op.id == action.id) {
                if (outcome == .failed) {
                    op.failure = outcome.failed.kind;
                    op.action = action.*;
                    return true;
                }
                if (op.control == .name or op.control == .topic) self.editing = null;
                if (op.control == .member) self.reason.set("");
                self.op = null;
            };
        },
        else => return false,
    }
    action.deinit();
    return true;
}

fn busy(self: *const Moderation) bool {
    return if (self.op) |op| op.failure == null else false;
}

fn submit(self: *Moderation, control: Control, target: Text, label: Text, request: Inbox.Action.Request) void {
    if (self.busy()) return;
    self.drop();
    self.confirm = .none;
    const id = self.env.?.worker.submit(request) orelse {
        self.notice = "Could not queue the request.";
        return;
    };
    self.op = .{ .id = id, .control = control, .target = hashOf(target), .label = label };
}

fn hashOf(text: Text) u64 {
    return std.hash.Wyhash.hash(0, text);
}

fn button(self: *const Moderation, c: *ui.Context, label: Text, variant: @FieldType(ui.ButtonOptions, "variant"), enabled: bool) bool {
    return ui.button(c, label, .{ .variant = variant, .size = 11, .focusable = true, .disabled = self.busy() or !enabled }).clicked and !self.busy() and enabled;
}

fn note(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = 11, .color = sys.tokens.on_surface_variant, .wrap = true });
}

/// Progress or failure of the request that `control` started.
fn status(self: *Moderation, c: *ui.Context, sys: design.System, control: Control, target: Text) void {
    if (self.notice) |text| ui.text(c, text, .{ .size = 11, .color = sys.tokens.warning, .wrap = true });
    const op = if (self.op) |*found| found else return;
    if (op.control != control or op.target != hashOf(target)) return;
    const failure = op.failure orelse return note(c, sys, "Working…");
    const message = if (failure == .unusable_power_levels)
        "The room's power levels are missing or unreadable, so no role was changed."
    else
        c.print("Could not {s}: {t}", .{ op.label, failure });
    ui.text(c, message, .{ .size = 11, .color = sys.tokens.warning, .wrap = true });
    const row = ui.div(c).row().gap(6);
    defer row.end();
    if (ui.button(c, "Retry", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
        if (self.env.?.worker.retryAction(op.action.?)) {
            op.action = null;
            op.failure = null;
        } else self.notice = "Could not queue the request.";
        c.changed = true;
    } else if (ui.button(c, "Dismiss", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
        self.drop();
        c.changed = true;
    }
}

fn field(self: *Moderation, c: *ui.Context, buffer: *ui.TextBuffer, key: Text, placeholder: Text, multiline: bool) void {
    const env = self.env.?;
    ui.key(c, c.print("{s}:{d}:{s}", .{ key, env.generation, env.room }));
    _ = ui.textField(c, buffer, .{ .placeholder = placeholder, .width = .fill, .size = 12, .multiline = multiline });
    if (buffer.last_id != 0) env.seen_edit_ids.put(gpa, buffer.last_id, {}) catch {};
}

/// The full ID, role and actions of `user_id`, if it is the selected member.
pub fn details(self: *Moderation, c: *ui.Context, sys: design.System, user_id: Text) void {
    const selected = self.member orelse return;
    if (!std.mem.eql(u8, selected, user_id)) return;
    const found = self.state() orelse return;
    const member = found.member orelse return;
    if (!std.mem.eql(u8, member.user_id, user_id)) return;
    const env = self.env.?;
    const shown = design.clip(member.user_id);
    ui.key(c, "member-details");
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    design.hLine(c, sys.tokens.outline_variant);
    ui.text(c, shown, .{ .size = 11, .wrap = true });
    const role = if (member.creator)
        "Creator"
    else if (member.level) |level| switch (level) {
        100 => "Admin",
        50 => "Moderator",
        else => c.print("{d}", .{level}),
    } else "Unknown";
    note(c, sys, c.print("Role: {s}", .{role}));

    const remove: Text = if (member.membership == .invite) "Remove invite" else "Remove from room";
    const request: @import("matrix").rooms.ModerationRequest = .{
        .room_id = env.room,
        .user_id = member.user_id,
        .reason = if (self.reason.text().len == 0) null else self.reason.text(),
    };
    const short = self.reason.text().len <= Client.max_reason;
    // Sync can withdraw a permission while the question is open.
    if ((self.confirm == .kick and member.kick == .denied) or (self.confirm == .ban and member.ban == .denied)) self.confirm = .none;
    switch (self.confirm) {
        .none, .public => {
            if (member.kick != .denied or member.ban != .denied) {
                self.field(c, &self.reason, "mod-reason", "Reason (optional)", false);
                note(c, sys, "Everyone in the room can see the reason.");
                if (!short) note(c, sys, "The reason is too long.");
                const row = ui.div(c).row().wFull().gap(6).wrapRows(4);
                defer row.end();
                if (member.kick != .denied and self.button(c, remove, .secondary, short)) self.confirm = .kick;
                if (member.ban != .denied and self.button(c, "Ban", .danger, short)) self.confirm = .ban;
            }
            const row = ui.div(c).row().wFull().gap(6).wrapRows(4);
            defer row.end();
            for (std.enums.values(Client.Role)) |value| {
                if (member.roles[@backingInt(value)] == null) continue;
                if (self.button(c, c.print("Make {s}", .{value.label()}), .ghost, true)) self.confirm = switch (value) {
                    .user => .user,
                    .moderator => .moderator,
                    .admin => .admin,
                };
            }
        },
        .kick => {
            ui.text(c, if (member.membership == .invite)
                c.print("Remove the invite of {s}?", .{shown})
            else
                c.print("Remove {s} from the room?", .{shown}), .{ .size = 11, .wrap = true });
            if (self.button(c, "Confirm removal", .danger, short)) self.submit(.member, user_id, "remove", .{ .kick_user = request });
            if (self.button(c, "Cancel", .ghost, true)) self.confirm = .none;
        },
        .ban => {
            ui.text(c, c.print("Ban {s}?", .{shown}), .{ .size = 11, .wrap = true });
            if (self.button(c, "Confirm ban", .danger, short)) self.submit(.member, user_id, "ban", .{ .ban_user = request });
            if (self.button(c, "Cancel", .ghost, true)) self.confirm = .none;
        },
        .user, .moderator, .admin => {
            const value: Client.Role = switch (self.confirm) {
                .user => .user,
                .moderator => .moderator,
                else => .admin,
            };
            // Sync can withdraw the offer while the question is open.
            const offer = member.roles[@backingInt(value)] orelse {
                self.confirm = .none;
                return;
            };
            ui.text(c, c.print("Change {s} to {s}?", .{ shown, value.label() }), .{ .size = 11, .wrap = true });
            if (offer.irreversible) ui.text(c, "You cannot undo this.", .{ .size = 11, .color = sys.tokens.warning, .wrap = true });
            if (self.button(c, "Confirm role", .primary, true)) self.submit(.member, user_id, "change the role", .{ .set_role = .{ .room_id = env.room, .user_id = member.user_id, .role = value } });
            if (self.button(c, "Cancel", .ghost, true)) self.confirm = .none;
        },
    }
    self.status(c, sys, .member, user_id);
}

/// Invited users, who are not members yet, and the collapsed list of banned users.
pub fn others(self: *Moderation, c: *ui.Context, sys: design.System) void {
    const found = self.state() orelse return;
    const tk = sys.tokens;
    if (found.invited.len > 0) ui.text(c, "Invited", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
    for (found.invited) |invited| {
        ui.key(c, c.print("invited:{s}", .{invited.user_id}));
        const card = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer card.end();
        if (person(c, sys, invited.user_id, invited.display_name)) self.toggle(invited.user_id);
        self.details(c, sys, invited.user_id);
    }
    if (found.banned_count == 0) return;
    ui.key(c, "banned");
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    if (ui.button(c, c.print("Banned users ({d})", .{found.banned_count}), .{ .variant = .ghost, .width = .fill, .size = 12, .focusable = true }).clicked) {
        self.bans_open = !self.bans_open;
        c.changed = true;
    }
    if (!self.bans_open) return;
    for (found.banned) |banned| {
        ui.key(c, c.print("ban:{s}", .{banned.user_id}));
        const card = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer card.end();
        ui.text(c, design.clip(banned.user_id), .{ .size = 11, .wrap = true });
        if (banned.unban != .denied and self.button(c, "Unban", .secondary, true)) {
            self.submit(.bans, banned.user_id, "unban", .{ .unban_user = .{ .room_id = self.env.?.room, .user_id = banned.user_id } });
        }
        self.status(c, sys, .bans, banned.user_id);
    }
}

/// A row that selects a person. True when it was pressed.
pub fn person(c: *ui.Context, sys: design.System, user_id: Text, display_name: ?Text) bool {
    const tk = sys.tokens;
    const label = design.clip(display_name orelse user_id);
    const row = ui.div(c).row().wFull().gap(10).itemsCenter().control();
    const interaction = c.interact(row.index, .{ .focusable = true });
    c.addA11y(row.index, .button, label, "", false, true);
    const avatar = ui.div(c).size(28, 28).rounded(sys.radius).bg(tk.surface_high).center();
    ui.text(c, @import("../Workspace.zig").initial(label), .{ .size = 10, .weight = .bold });
    avatar.end();
    const column = ui.div(c).column().grow().gap(1);
    ui.text(c, label, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
    if (display_name != null) ui.text(c, design.clip(user_id), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
    column.end();
    row.end();
    if (interaction.clicked) c.changed = true;
    return interaction.clicked;
}

/// Name, topic and join rule, editable where permitted.
pub fn settings(self: *Moderation, c: *ui.Context, sys: design.System) void {
    const found = self.state() orelse return;
    const env = self.env.?;
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "Room settings", .{ .size = 12, .weight = .semibold, .color = sys.tokens.on_surface_variant });
    self.textSetting(c, sys, .name, found.name, found.set_name);
    self.textSetting(c, sys, .topic, found.topic, found.set_topic);

    const rule = found.join_rule orelse return;
    note(c, sys, c.print("Join rule: {s}", .{switch (rule) {
        .public => "Public",
        .invite => "Invite only",
        .knock => "Knock",
        .restricted, .knock_restricted => "Restricted",
        .private => "Private",
        .unknown => "Unknown",
    }}));
    // Other rules carry conditions that switching would lose for good.
    if (found.set_join_rule != .denied and (rule == .public or rule == .invite)) {
        if (self.confirm == .public) {
            ui.text(c, "Anyone will be able to join this room. Make it public?", .{ .size = 11, .wrap = true });
            if (self.button(c, "Confirm public", .danger, true)) self.submit(.join_rule, "", "change the join rule", .{ .set_join_rule = .{ .room_id = env.room, .public = true } });
            if (self.button(c, "Cancel", .ghost, true)) self.confirm = .none;
        } else if (rule == .invite) {
            if (self.button(c, "Make public", .secondary, true)) self.confirm = .public;
        } else if (self.button(c, "Make invite only", .secondary, true)) {
            self.submit(.join_rule, "", "change the join rule", .{ .set_join_rule = .{ .room_id = env.room, .public = false } });
        }
    }
    self.status(c, sys, .join_rule, "");
}

fn textSetting(self: *Moderation, c: *ui.Context, sys: design.System, control: Control, current: Text, allowed: @import("matrix").permissions.Decision) void {
    const is_name = control == .name;
    ui.key(c, if (is_name) "set-name" else "set-topic");
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    const label: Text = if (is_name) "Name" else "Topic";
    note(c, sys, c.print("{s}: {s}", .{ label, if (current.len == 0) "none" else design.clip(current) }));
    if (allowed == .denied) return;
    const buffer = if (is_name) &self.name else &self.topic;
    if (self.editing != control) {
        if (self.button(c, if (is_name) "Edit name" else "Edit topic", .ghost, true)) {
            self.editing = control;
            buffer.set(current);
        }
    } else {
        self.field(c, buffer, if (is_name) "name-field" else "topic-field", label, !is_name);
        const limit: usize = if (is_name) Client.max_name else Client.max_topic;
        const short = buffer.text().len <= limit;
        if (!short) note(c, sys, "This is too long.");
        const row = ui.div(c).row().gap(6);
        defer row.end();
        if (self.button(c, if (is_name) "Save name" else "Save topic", .primary, short)) {
            const room = self.env.?.room;
            self.submit(control, "", if (is_name) "rename the room" else "set the topic", if (is_name)
                .{ .set_room_name = .{ .room_id = room, .name = buffer.text() } }
            else
                .{ .set_room_topic = .{ .room_id = room, .topic = buffer.text() } });
        }
        if (self.button(c, "Cancel", .ghost, true)) self.editing = null;
    }
    self.status(c, sys, control, "");
}
