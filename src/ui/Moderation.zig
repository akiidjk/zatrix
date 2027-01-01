//! The moderation controls: the card of a member, banned and invited users, and the settings of a room
//! or Space, in the side panel and in a dialog. Nothing is echoed locally: the next sync delivers a change.
//! Names, topics and reasons are server text of strangers, drawn as bounded plain text.
const std = @import("std");
const i18n = @import("../i18n.zig");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const PackEditor = @import("PackEditor.zig");
const LongList = @import("LongList.zig");
const Presence = @import("Presence.zig");
const Dialog = @import("Dialog.zig");
const OwnColor = @import("OwnColor.zig");
const NewMessage = @import("NewMessage.zig");
const PersonMenu = @import("PersonMenu.zig");
const ContextMenu = @import("ContextMenu.zig");
const Moderation = @This();
const Client = Inbox.Moderation;
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Said wherever a picture of a room or Space is chosen.
pub const picture_note = i18n.mark("It is never encrypted. A photo is sent as it is, also with the place if the camera saved it.");

/// What the current frame shows. Set before anything is drawn.
pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    room: Text,
    /// Scopes text fields, so no undo history crosses sessions or rooms.
    generation: u64,
    seen_edit_ids: *std.AutoHashMapUnmanaged(u64, void),
    avatars: *Avatars,
    packs: *PackEditor,
    /// The Spaces that list the room.
    parents: []const Text = &.{},
    is_space: bool = false,
};

/// Where a request was started, which is where its failure shows.
const Control = enum { member, ignore, bans, name, topic, address, avatar, join_rule, knock, history, guests, encryption, levels, roles, upgrade };

const RoleEdit = struct {
    /// Null for a new role.
    level: ?i64,
    color: ?u24,
    icon: ?Client.RoleIcon = null,
    picks_color: bool = false,
};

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

const Confirm = enum { none, ignore, kick, ban, role, encrypt, upgrade };
pub const FullTab = enum { general, advanced, members, roles, permissions, requests, banned, packs };
const thresholds = std.enums.values(Client.Threshold);
/// What has a text field of its own that is always there.
const texts = [_]Control{ .name, .topic, .address };

env: ?Env = null,
/// The user whose card is open.
member: ?[]u8 = null,
/// The menu of a person, wherever they are listed.
person_menu: PersonMenu = .{},
/// The card of `member` was asked for a direct chat.
wants_message: bool = false,
/// The card of `member` was asked for a report.
wants_report: bool = false,
/// What the user wrote here. Counted when the card opens.
activity: Client.Activity = .{},
/// The request that counts, or null if it failed.
counting: ?u64 = null,
bans_open: bool = false,
full_tab: FullTab = .general,
/// The member whose row in the dialog had the keyboard last, by `hashOf`.
list_focus: u64 = 0,
confirm: Confirm = .none,
/// What `Confirm.role` asks about.
new_role: struct { level: i64, on: bool } = .{ .level = 0, .on = true },
/// The list of roles to give to `member` is open.
role_picker: bool = false,
/// The button that opened it.
role_button: u64 = 0,
role_search: ui.TextBuffer = .{},
/// The entry that Enter chooses.
role_at: usize = 0,
/// The role that is being changed or made, with `role_name` and `role_level`.
role_edit: ?RoleEdit = null,
/// The role whose permissions modal is open.
role_info: ?i64 = null,
role_name: ui.TextBuffer = .{},
role_level: ui.TextBuffer = .{},
picker: OwnColor.Picker = .{},
/// By `texts`: a hash of what the server has, as the field last took it over.
kept: [texts.len]?u64 = @splat(null),
/// By `texts`: a hash of what was sent, until a sync brings it.
sent: [texts.len]?u64 = @splat(null),
reason: ui.TextBuffer = .{},
name: ui.TextBuffer = .{},
topic: ui.TextBuffer = .{},
address: ui.TextBuffer = .{},
/// Who can join, as chosen and not yet confirmed. `accessDialog` asks.
access: ?Client.Access = null,
/// Who can read older messages, as chosen and not yet saved.
history: ?Client.History = null,
/// Why the next request to join is rejected.
knock_reason: ui.TextBuffer = .{},
version: ui.TextBuffer = .{},
/// The levels as they were when the user began to change them. Only what differs from these is sent, so
/// that a change from elsewhere stays.
levels: ?Client.Levels = null,
level_fields: [thresholds.len]ui.TextBuffer = @splat(.{}),
/// The room that an upgrade made, for the caller to open and to free.
replacement: ?[]u8 = null,
/// At most one request runs, and every button is off while it does.
op: ?Op = null,
/// Hash of the focus the worker was told last.
focused: u64 = 0,
/// Hash of the room ID last requested from the worker.
focused_room: u64 = 0,
/// Action ID of the focus request for the current room, so a stale snapshot from an earlier room switch is ignored.
room_focus_id: u64 = 0,
/// The last request of all.
focus_id: u64 = 0,
notice: ?struct { control: Control, text: Text } = null,

/// Takes the user whose card asked for a direct chat, and closes it. The caller frees the ID.
pub fn takeMessage(self: *Moderation) ?[]u8 {
    return self.take(&self.wants_message);
}

/// The same for a report.
pub fn takeReport(self: *Moderation) ?[]u8 {
    return self.take(&self.wants_report);
}

fn take(self: *Moderation, wants: *bool) ?[]u8 {
    if (!wants.*) return null;
    wants.* = false;
    const user_id = self.member orelse return null;
    self.member = null;
    self.select(null);
    return user_id;
}

pub fn deinit(self: *Moderation) void {
    self.roomChanged();
    self.reason.deinit();
    self.name.deinit();
    self.topic.deinit();
    self.address.deinit();
    self.knock_reason.deinit();
    self.version.deinit();
    self.role_name.deinit();
    self.role_search.deinit();
    self.role_level.deinit();
    self.picker.deinit();
    for (&self.level_fields) |*buffer| buffer.deinit();
    if (self.replacement) |id| gpa.free(id);
}

/// Forgets everything about the room that was shown, so that a late answer is ignored.
pub fn roomChanged(self: *Moderation) void {
    self.env = null;
    self.person_menu.deinit();
    self.select(null);
    self.bans_open = false;
    self.full_tab = .general;
    self.forgetTexts();
    self.knock_reason.set("");
    self.version.set("");
    for (&self.level_fields) |*buffer| buffer.set("");
    self.access = null;
    self.history = null;
    self.levels = null;
    self.role_edit = null;
    self.role_info = null;
    self.drop();
    self.focused = 0;
    self.focused_room = 0;
}

fn drop(self: *Moderation) void {
    if (self.op) |*op| if (op.action) |*action| action.deinit();
    self.op = null;
    self.notice = null;
}

pub fn select(self: *Moderation, user_id: ?Text) void {
    const next: ?[]u8 = if (user_id) |id| gpa.dupe(u8, id) catch return else null;
    if (self.member) |old| gpa.free(old);
    self.member = next;
    self.confirm = .none;
    self.role_picker = false;
    self.reason.set("");
    self.activity = .{};
    self.counting = null;
    if (next) |id| if (self.env) |env| self.count(env.worker, env.room, id);
}

fn count(self: *Moderation, worker: *Inbox.Worker, room: Text, user_id: Text) void {
    self.counting = worker.submit(.{ .count_messages = .{ .room_id = room, .user_id = user_id, .so_far = self.activity } });
}

/// Opens the card of a user of the room.
pub fn open(self: *Moderation, c: *ui.Context, user_id: Text) void {
    self.select(user_id);
    // The field that had it must not get what is typed now.
    c.focus = 0;
    c.changed = true;
}

/// Closes the innermost layer. False if there was none.
pub fn escape(self: *Moderation) bool {
    if (self.role_picker) self.role_picker = false else if (self.role_info != null) self.role_info = null else if (self.confirm != .none) self.confirm = .none else if (self.access != null) self.access = null else if (self.history != null) self.history = null else if (self.levels != null) self.levels = null else if (self.role_edit != null) self.role_edit = null else if (self.member != null) self.select(null) else if (self.isEdited()) self.forgetTexts() else return false;
    return true;
}

/// What a field says. The spaces around an address do not count.
fn typedOf(self: *Moderation, index: usize) Text {
    const text = self.bufferOf(index).text();
    return if (texts[index] == .address) std.mem.trim(u8, text, " ") else text;
}

fn bufferOf(self: *Moderation, index: usize) *ui.TextBuffer {
    return switch (texts[index]) {
        .name => &self.name,
        .topic => &self.topic,
        else => &self.address,
    };
}

/// The fields then take over again what the server has.
fn forgetTexts(self: *Moderation) void {
    for (0..texts.len) |index| self.bufferOf(index).set("");
    self.kept = @splat(null);
    self.sent = @splat(null);
}

/// Whether a field has something that was not sent.
fn isEdited(self: *Moderation) bool {
    for (self.kept, self.sent, 0..) |kept, sent, index| if (kept) |hash| {
        const now = hashOf(self.typedOf(index));
        if (now != hash and now != sent) return true;
    };
    return false;
}

/// What the worker has to check. The menu says what the user may do too, also in a voice room of the
/// sidebar.
fn wanted(self: *const Moderation, room: Text) struct { room: Text, user: ?Text, hash: u64 } {
    const user = self.member orelse self.person_menu.user;
    const target = if (self.member == null) (self.person_menu.room orelse room) else room;
    var hash: std.hash.Wyhash = .init(1);
    hash.update(target);
    hash.update(&.{ 0, @intFromBool(self.bans_open), @intFromBool(user != null) });
    hash.update(user orelse "");
    return .{ .room = target, .user = user, .hash = hash.final() };
}

/// Whether the worker checked just that. An older answer may be about the same user, but one about
/// nobody can still follow it.
pub fn isChecked(self: *const Moderation, worker: *const Inbox.Worker, room: Text) bool {
    return self.wanted(room).hash == self.focused and worker.rooms.moderation_focus_id >= self.focus_id;
}

/// Tells the worker what to check, when that changed.
pub fn focus(self: *Moderation, worker: *Inbox.Worker, room: Text) void {
    const next = self.wanted(room);
    if (next.hash == self.focused) return;
    const room_hash = hashOf(next.room);
    const is_new_room = self.focused == 0 or self.focused_room != room_hash;
    if (worker.submit(.{ .focus_moderation = .{ .room_id = next.room, .user_id = next.user, .bans = self.bans_open } })) |id| {
        self.focused = next.hash;
        self.focus_id = id;
        if (is_new_room) {
            self.focused_room = room_hash;
            self.room_focus_id = id;
        }
    }
}

/// The synced permissions of `room`. Null until the worker checked it.
pub fn stateFor(self: *const Moderation, worker: *const Inbox.Worker, room: Text) ?*const Client.State {
    if (worker.rooms.moderation_focus_id < self.room_focus_id) return null;
    const found = &(worker.rooms.moderation orelse return null);
    return if (std.mem.eql(u8, found.room_id, room)) found else null;
}

/// The synced permissions of the shown room. Null until the worker checked it.
pub fn state(self: *const Moderation) ?*const Client.State {
    const env = self.env orelse return null;
    return self.stateFor(env.worker, env.room);
}

/// Takes a completed moderation action. False for any other, which the caller keeps.
pub fn complete(self: *Moderation, worker: *Inbox.Worker, action: *Inbox.Action) bool {
    switch (action.request) {
        .focus_moderation => {},
        .count_messages => |request| if (self.counting == action.id) {
            self.counting = null;
            if (action.outcome.? == .activity) {
                self.activity = action.outcome.?.activity;
                if (!self.activity.done) self.count(worker, request.room_id, self.member.?);
            }
        },
        .kick_user, .ban_user, .unban_user, .set_role, .describe_role, .forget_role, .set_room_name, .set_room_topic, .set_room_address, .set_room_avatar, .remove_room_avatar, .set_join_rule, .invite_user, .set_ignored_user, .set_history_visibility, .set_guest_access, .enable_encryption, .set_power_levels, .upgrade_room => {
            const outcome = action.outcome.?;
            // Others invite too, and the settings end an ignore.
            if ((action.request == .invite_user or action.request == .set_ignored_user) and (self.op == null or self.op.?.id != action.id)) return false;
            if (self.op) |*op| if (op.id == action.id) {
                if (outcome == .failed) {
                    // The reason shows in the card.
                    self.role_picker = false;
                    op.failure = outcome.failed.kind;
                    op.action = action.*;
                    return true;
                }
                switch (op.control) {
                    .name, .topic, .address => |control| {
                        const index = std.mem.findScalar(Control, &texts, control).?;
                        // What was typed since then is not sent.
                        self.sent[index] = hashOf(switch (action.request) {
                            .set_room_name => |request| request.name,
                            .set_room_topic => |request| request.topic,
                            else => action.request.set_room_address.address,
                        });
                    },
                    .join_rule => self.access = null,
                    .knock => self.knock_reason.set(""),
                    .history => self.history = null,
                    .levels => self.levels = null,
                    .roles => self.role_edit = null,
                    .upgrade => {
                        if (self.replacement) |old| gpa.free(old);
                        self.replacement = gpa.dupe(u8, outcome.room_id) catch null;
                    },
                    else => {},
                }
                if (op.control == .member) self.reason.set("");
                // The user is gone, and so are their details.
                if (action.request == .kick_user or action.request == .ban_user) if (self.member) |id| if (op.target == hashOf(id)) self.select(null);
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
        self.notice = .{ .control = control, .text = i18n.mark("Could not queue the request.") };
        return;
    };
    self.op = .{ .id = id, .control = control, .target = hashOf(target), .label = label };
}

pub fn hashOf(text: Text) u64 {
    return std.hash.Wyhash.hash(0, text);
}

fn button(self: *const Moderation, c: *ui.Context, sys: design.System, label: Text, variant: @FieldType(ui.ButtonOptions, "variant"), enabled: bool) bool {
    return ui.button(c, label, .{ .variant = variant, .size = sys.size(.caption), .focusable = true, .disabled = self.busy() or !enabled }).clicked and !self.busy() and enabled;
}

fn note(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .wrap = true });
}

/// Progress or failure of the request that `control` started.
fn status(self: *Moderation, c: *ui.Context, sys: design.System, control: Control, target: Text) void {
    if (self.notice) |notice| if (notice.control == control) ui.text(c, sys.tr(notice.text), .{ .size = sys.size(.caption), .color = sys.tokens.warning, .wrap = true });
    const op = if (self.op) |*found| found else return;
    if (op.control != control or op.target != hashOf(target)) return;
    const failure = op.failure orelse return note(c, sys, sys.t("Working…"));
    const message = if (failure == .unusable_power_levels)
        sys.t("The room's power levels are missing or unreadable, so nothing was changed.")
    else if (control == .upgrade and failure == .invalid_request)
        sys.t("The server cannot make a room of this version.")
    else if (control == .avatar and failure == .file)
        sys.t("This file cannot be read, or is no picture that can be used.")
    else
        sys.fmt(c, "Could not {s}: {s}", .{ sys.tr(op.label), sys.tr(failure.text()) });
    ui.text(c, message, .{ .size = sys.size(.caption), .color = sys.tokens.warning, .wrap = true });
    const row = ui.div(c).row().gap(6);
    defer row.end();
    if (ui.button(c, sys.t("Retry"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
        if (self.env.?.worker.retryAction(op.action.?)) {
            op.action = null;
            op.failure = null;
        } else self.notice = .{ .control = control, .text = sys.t("Could not queue the request.") };
        c.changed = true;
    } else if (ui.button(c, sys.t("Dismiss"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
        self.drop();
        c.changed = true;
    }
}

fn field(self: *Moderation, c: *ui.Context, sys: design.System, buffer: *ui.TextBuffer, key: Text, placeholder: Text, multiline: bool) bool {
    const env = self.env.?;
    ui.key(c, c.print("{s}:{d}:{s}", .{ key, env.generation, env.room }));
    const entered = ui.textField(c, buffer, .{ .placeholder = placeholder, .width = .fill, .size = sys.size(.label), .multiline = multiline }).submitted;
    if (buffer.last_id != 0) env.seen_edit_ids.put(gpa, buffer.last_id, {}) catch {};
    return entered;
}

/// The direct chat to make a favourite, or to take from them.
pub const Favourite = struct { room_id: Text, on: bool };

/// The card of the selected user, over the whole window. Only what was synced to this device, so
/// opening it tells no server anything.
pub fn card(self: *Moderation, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, here: ?Inbox.Room, me: Text) ?Favourite {
    const asked = self.cardPanel(c, sys, rooms, here, me);
    if (self.role_picker) self.rolePicker(c, sys);
    return asked;
}

fn cardPanel(self: *Moderation, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, here: ?Inbox.Room, me: Text) ?Favourite {
    const user_id = self.member orelse return null;
    const env = self.env orelse return null;
    var asked: ?Favourite = null;
    const tk = sys.tokens;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    ui.key(c, "user-card");
    const backdrop = ui.div(c).fixed().sizeFull().bg(ui.Color.black.alpha(0.55)).layer(10).itemsCenter().pt(80).px(16).occlude();
    defer backdrop.end();
    if (self.role_picker) ui.access.hide(c, backdrop.index);
    const beside = c.interact(backdrop.index, .{});
    const modal = ui.div(c).column().w(@min(420, c.size.w - 32)).maxH(@max(120, c.size.h - 100)).rounded(sys.radius_md).bg(tk.surface_low).border(tk.outline_variant).borderW(1).p(18).gap(14).scrollY().occlude();
    defer modal.end();

    var in_room = false;
    var shared: usize = 0;
    for (rooms) |room| for (room.members) |member| {
        if (!std.mem.eql(u8, member.user_id, user_id)) continue;
        shared += 1;
        break;
    };
    if (here) |room| for (room.members) |member| if (std.mem.eql(u8, member.user_id, user_id)) {
        in_room = true;
    };
    const name = if (in_room) design.personName(c, here.?.members, user_id) else design.knownPerson(c, rooms, user_id).name;
    const is_me = std.mem.eql(u8, user_id, me);
    var closed = beside.clicked;
    {
        const top = ui.div(c).row().wFull().gap(12).itemsStart();
        defer top.end();
        const avatar = ui.div(c).size(56, 56).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        env.avatars.view(c, avatar, user_id, @import("../Workspace.zig").initial(name), 56, sys.radius, 20);
        avatar.end();
        const column = ui.div(c).column().grow().minW(0).gap(3);
        ui.text(c, name, .{ .size = sys.size(.title), .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, design.clip(user_id), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
        note(c, sys, if (is_me) sys.t("You") else if (in_room) sys.t("In this room") else sys.t("Not in this room"));
        if (env.worker.presenceOf(user_id)) |entry| Presence.line(c, sys, entry, .label);
        column.end();
        if (design.iconButton(c, "user-card-close", .close, false, sys, sys.t("Close"))) closed = true;
    }
    {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        if (!is_me and design.actionButton(c, sys, "card-message", .forum, sys.t("Message"), .{ .style = .primary, .grow = true })) self.wants_message = true;
        // The person is a favourite by the chat with them, as other clients know it.
        if (!is_me) if (NewMessage.existing(rooms, user_id)) |chat| {
            if (design.actionButton(c, sys, "card-favourite", if (chat.favourite) .star_filled else .star, if (chat.favourite) sys.t("Unfavourite") else sys.t("Favourite"), .{ .icon_only = true })) asked = .{ .room_id = chat.id, .on = !chat.favourite };
        };
        if (design.actionButton(c, sys, "card-copy", .copy, sys.t("Copy ID"), .{ .icon_only = !is_me })) c.clipboard.write(c.clipboard.ctx, user_id);
        if (!is_me) {
            const is_ignored = Inbox.Ignored.has(env.worker.rooms.ignored, user_id);
            if (design.actionButton(c, sys, "card-ignore", .eye_off, if (is_ignored) sys.t("Unignore user") else sys.t("Ignore user"), .{ .icon_only = true, .active = is_ignored, .enabled = !self.busy() })) {
                if (is_ignored) self.submit(.ignore, user_id, sys.t("unignore them"), .{ .set_ignored_user = .{ .user_id = user_id, .ignored = false } }) else self.confirm = .ignore;
            }
            if (design.actionButton(c, sys, "card-report", .flag, sys.t("Report user…"), .{ .icon_only = true })) self.wants_report = true;
        }
    }
    if (!is_me) self.ignoring(c, sys, user_id, name);
    design.hLine(c, tk.outline_variant);

    const activity = self.activity;
    const failed = !activity.done and self.counting == null;
    fact(c, sys, sys.t("Messages here"), if (failed) sys.t("Unknown") else c.print("{d}{s}", .{ activity.messages, if (activity.done) "" else "…" }));
    if (activity.first_ms) |ms| fact(c, sys, sys.t("First message"), sys.dateText(c, sys.chat.clock.day(ms)));
    if (activity.last_ms) |ms| fact(c, sys, sys.t("Last message"), sys.dateText(c, sys.chat.clock.day(ms)));
    if (!is_me) fact(c, sys, sys.t("Rooms you share"), c.print("{d}", .{shared}));
    note(c, sys, sys.t("Counted in the history on this device. Scroll up in the room to load more."));
    self.details(c, sys, user_id, name);
    if (closed) {
        self.select(null);
        c.changed = true;
    }
    return asked;
}

/// What hiding the messages and invites of the user means, which needs no permission of the room.
fn ignoring(self: *Moderation, c: *ui.Context, sys: design.System, user_id: Text, name: Text) void {
    const is_ignored = Inbox.Ignored.has(self.env.?.worker.rooms.ignored, user_id);
    if (is_ignored and self.confirm == .ignore) self.confirm = .none;
    if (is_ignored) note(c, sys, sys.t("You ignore this user, so their messages and invites are hidden."));
    if (self.confirm == .ignore) {
        const alert = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(sys.tokens.warning_container).border(sys.tokens.warning).borderW(1);
        defer alert.end();
        ui.text(c, sys.fmt(c, "Ignore {s}? You no longer see their messages and invites in any room, and get no notifications of them. They are not told. You can end it here or in the privacy settings.", .{name}), .{ .size = sys.size(.caption), .color = sys.tokens.on_warning_container, .wrap = true });
        const row = ui.div(c).row().gap(6);
        defer row.end();
        if (self.button(c, sys, sys.t("Confirm ignore"), .danger, true)) {
            self.submit(.ignore, user_id, sys.t("ignore them"), .{ .set_ignored_user = .{ .user_id = user_id, .ignored = true } });
        }
        if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.confirm = .none;
    }
    self.status(c, sys, .ignore, user_id);
}

fn fact(c: *ui.Context, sys: design.System, label: Text, value: Text) void {
    const row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
    defer row.end();
    ui.text(c, label, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    ui.text(c, value, .{ .size = sys.size(.label), .weight = .semibold });
}

/// The role and actions of the selected user, once the worker checked them.
fn details(self: *Moderation, c: *ui.Context, sys: design.System, user_id: Text, shown: Text) void {
    const found = self.state() orelse return;
    const member = found.member orelse return;
    if (!std.mem.eql(u8, member.user_id, user_id)) return;
    const env = self.env.?;
    ui.key(c, "member-details");
    const box = ui.div(c).column().wFull().gap(12);
    defer box.end();
    design.hLine(c, sys.tokens.outline_variant);
    self.memberRoles(c, sys, found, member);

    const remove: Text = if (member.membership == .invite) sys.t("Remove invite") else sys.t("Remove from room");
    const request: @import("matrix").rooms.ModerationRequest = .{
        .room_id = env.room,
        .user_id = member.user_id,
        .reason = if (self.reason.text().len == 0) null else self.reason.text(),
    };
    const short = self.reason.text().len <= Client.max_reason;
    // Sync can withdraw a permission while the question is open.
    if ((self.confirm == .kick and member.kick == .denied) or (self.confirm == .ban and member.ban == .denied)) self.confirm = .none;
    switch (self.confirm) {
        .none, .ignore, .encrypt, .upgrade => {
            const free = !self.busy();
            if (member.kick != .denied or member.ban != .denied) {
                {
                    const group = ui.div(c).column().wFull().gap(6);
                    defer group.end();
                    _ = self.field(c, sys, &self.reason, "mod-reason", sys.t("Reason (optional)"), false);
                    note(c, sys, if (short) sys.t("Everyone in the room can see the reason.") else sys.t("The reason is too long."));
                }
                const row = ui.div(c).row().wFull().gap(8);
                defer row.end();
                if (member.kick != .denied and design.actionButton(c, sys, "member-kick", .log_out, remove, .{ .style = .danger, .grow = true, .enabled = free and short })) self.confirm = .kick;
                if (member.ban != .denied and design.actionButton(c, sys, "member-ban", .close, sys.t("Ban"), .{ .style = .danger, .grow = true, .enabled = free and short })) self.confirm = .ban;
            }
        },
        .kick => {
            const alert = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(sys.tokens.error_container).border(sys.tokens.@"error").borderW(1);
            ui.text(c, if (member.membership == .invite)
                sys.fmt(c, "Remove the invite of {s}?", .{shown})
            else
                sys.fmt(c, "Remove {s} from the room?", .{shown}), .{ .size = sys.size(.caption), .color = sys.tokens.on_error_container, .wrap = true });
            const brow = ui.div(c).row().gap(6);
            if (self.button(c, sys, sys.t("Confirm removal"), .danger, short)) self.submit(.member, user_id, sys.t("remove"), .{ .kick_user = request });
            if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.confirm = .none;
            brow.end();
            alert.end();
        },
        .ban => {
            const alert = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(sys.tokens.error_container).border(sys.tokens.@"error").borderW(1);
            ui.text(c, sys.fmt(c, "Ban {s}?", .{shown}), .{ .size = sys.size(.caption), .color = sys.tokens.on_error_container, .wrap = true });
            const brow = ui.div(c).row().gap(6);
            if (self.button(c, sys, sys.t("Confirm ban"), .danger, short)) self.submit(.member, user_id, sys.t("ban"), .{ .ban_user = request });
            if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.confirm = .none;
            brow.end();
            alert.end();
        },
        .role => {
            // Sync can withdraw the offer while the question is open.
            const offer = member.change(self.new_role.level, self.new_role.on) orelse {
                self.confirm = .none;
                return;
            };
            const alert = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(sys.tokens.warning_container).border(sys.tokens.warning).borderW(1);
            ui.text(c, sys.fmt(c, "Change {s} to {s}?", .{ shown, roleName(c, sys, found, offer.result) }), .{ .size = sys.size(.caption), .color = sys.tokens.on_warning_container, .wrap = true });
            if (offer.irreversible) ui.text(c, sys.t("You cannot undo this."), .{ .size = sys.size(.caption), .color = sys.tokens.on_warning_container, .weight = .semibold, .wrap = true });
            const brow = ui.div(c).row().gap(6);
            if (self.button(c, sys, sys.t("Confirm role"), .primary, true)) self.submit(.member, user_id, sys.t("change the role"), .{ .set_role = .{ .room_id = env.room, .user_id = member.user_id, .level = offer.level, .on = self.new_role.on } });
            if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.confirm = .none;
            brow.end();
            alert.end();
        },
    }
    self.status(c, sys, .member, user_id);
}

/// The roles of the member, each with a button that takes it away, and one that opens the list of the others.
fn memberRoles(self: *Moderation, c: *ui.Context, sys: design.System, found: *const Client.State, member: Client.Member) void {
    const tk = sys.tokens;
    ui.text(c, sys.t("Roles"), .{ .size = sys.size(.label), .weight = .semibold });
    const row = ui.div(c).row().wFull().gap(6).itemsCenter().wrapRows(6);
    defer row.end();
    if (member.held.len == 0) {
        const label = if (member.creator) sys.t("Creator") else if (member.level) |level| roleName(c, sys, found, level) else sys.t("Unknown");
        const chip = memberChip(c, sys);
        design.icon(c, if (member.creator) .shield else .users, 13, tk.on_surface_variant);
        ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
        chip.end();
    }
    for (member.held) |held| {
        const label = roleName(c, sys, found, held.level);
        ui.key(c, c.print("held:{d}", .{held.level}));
        const chip = memberChip(c, sys);
        defer chip.end();
        const role = found.role(held.level);
        roleMark(c, sys, if (role) |r| r.color else null, if (role) |r| r.icon else null, 13);
        ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
        const offer = held.take orelse continue;
        const box = ui.div(c).size(design.space.target_min, design.space.target_min).rounded(sys.radius_sm).center().hover(tk.surface_highest).control();
        design.icon(c, .close, 11, tk.on_surface_variant);
        box.end();
        ui.access.describe(c, box.index, .{ .role = .button, .label = sys.fmt(c, "Take the role {s} away", .{label}), .enabled = !self.busy() });
        if (c.interact(box.index, .{ .focusable = true }).clicked) self.changeRole(c, sys, member, offer, false);
    }
    if (member.offers.len == 0) return;
    const add = ui.div(c).size(26, 26).rounded(sys.radius_sm).center().border(tk.outline_variant).borderW(1).hover(tk.surface_highest).control();
    design.icon(c, .plus, 13, tk.on_surface_variant);
    add.end();
    self.role_button = add.id();
    ui.access.describe(c, add.index, .{ .role = .button, .label = sys.t("Add a role") });
    if (c.interact(add.index, .{ .focusable = true }).clicked) {
        self.role_picker = true;
        self.role_at = 0;
        self.role_search.set("");
        self.role_search.focus();
        c.changed = true;
    }
}

fn memberChip(c: *ui.Context, sys: design.System) ui.Div {
    return ui.div(c).row().h(26).maxW(240).px(8).gap(6).itemsCenter().rounded(sys.radius_sm).bg(sys.tokens.surface_high).border(sys.tokens.outline_variant).borderW(1);
}

/// Asks first only if the account could not undo it.
fn changeRole(self: *Moderation, c: *ui.Context, sys: design.System, member: Client.Member, offer: Client.Offer, on: bool) void {
    if (self.busy()) return;
    c.changed = true;
    if (offer.irreversible) {
        self.role_picker = false;
        self.new_role = .{ .level = offer.level, .on = on };
        self.confirm = .role;
        return;
    }
    self.submit(.member, member.user_id, sys.t("change the role"), .{ .set_role = .{ .room_id = self.env.?.room, .user_id = member.user_id, .level = offer.level, .on = on } });
}

/// The roles that the member does not have, with a search. It stays open to give several.
fn rolePicker(self: *Moderation, c: *ui.Context, sys: design.System) void {
    const tk = sys.tokens;
    const found = self.state() orelse return;
    const member = found.member orelse return;
    const user_id = self.member orelse return;
    if (!std.mem.eql(u8, member.user_id, user_id) or member.offers.len == 0) {
        self.role_picker = false;
        return;
    }
    const query = std.mem.trim(u8, self.role_search.text(), " ");
    var shown: std.ArrayList(Client.Offer) = .empty;
    for (member.offers) |offer| {
        if (std.ascii.findIgnoreCase(roleName(c, sys, found, offer.level), query) != null) shown.append(c.alloc(), offer) catch return;
    }
    var chosen: ?usize = null;
    const at_before = self.role_at;
    if (shown.items.len > 0) {
        self.role_at = @min(self.role_at, shown.items.len - 1);
        const n = shown.items.len;
        // Enter alone must not give the highest role.
        if (design.takeListKey(c, query.len > 0 or self.role_at > 0)) |key| switch (key) {
            .up => self.role_at = (self.role_at + n - 1) % n,
            .down => self.role_at = (self.role_at + 1) % n,
            .choose => chosen = self.role_at,
        };
    }
    const entry_h = 34;
    const list_h: f32 = @as(f32, @floatFromInt(std.math.clamp(shown.items.len, 1, 7))) * entry_h;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    const pop = design.popover(c, sys, "role-picker", c.rects.get(self.role_button) orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 }, @min(280, c.size.w - 16), list_h + 58);
    defer pop.end();
    const inner = ui.div(c).column().wFull().p(8).gap(6);
    defer inner.end();
    const before = hashOf(self.role_search.text());
    _ = self.field(c, sys, &self.role_search, "role-search", sys.t("Search roles"), false);
    if (hashOf(self.role_search.text()) != before) self.role_at = 0;
    ui.key(c, "role-list");
    const list = ui.div(c).column().wFull().h(list_h).scrollY();
    if (self.role_at != at_before) {
        const top = @as(f32, @floatFromInt(self.role_at)) * entry_h;
        const offset = c.scroll.get(list.id()) orelse 0;
        c.scroll.put(c.gpa, list.id(), std.math.clamp(offset, top + entry_h - list_h, top)) catch {};
    }
    if (shown.items.len == 0) note(c, sys, sys.t("No role has this name."));
    for (shown.items, 0..) |offer, index| {
        const role = found.role(offer.level) orelse continue;
        ui.key(c, c.print("role-pick:{d}", .{offer.level}));
        const row = ui.div(c).row().wFull().h(entry_h).px(8).gap(10).itemsCenter().rounded(sys.radius_sm).bg(if (index == self.role_at) tk.surface_highest else tk.surface_low).hover(tk.surface_highest).control();
        roleMark(c, sys, role.color, role.icon, 14);
        const label = roleName(c, sys, found, offer.level);
        const words = ui.div(c).row().grow().minW(0);
        ui.text(c, label, .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        words.end();
        ui.text(c, c.print("{d}", .{offer.level}), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        row.end();
        ui.access.describe(c, row.index, .{ .role = .button, .label = label, .enabled = !self.busy() });
        if (c.interact(row.index, .{}).clicked) chosen = index;
    }
    list.end();
    if (pop.beside) {
        self.role_picker = false;
        c.changed = true;
    }
    if (chosen) |index| self.changeRole(c, sys, member, shown.items[index], true);
}

/// Invited users, who are not members yet, and the collapsed list of banned users.
pub fn others(self: *Moderation, c: *ui.Context, sys: design.System) void {
    const found = self.state() orelse return;
    const tk = sys.tokens;
    if (found.invited.len > 0) ui.text(c, sys.t("Invited"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
    for (found.invited) |invited| {
        ui.key(c, c.print("invited:{s}", .{invited.user_id}));
        const box = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer box.end();
        if (person(c, sys, self.env.?.avatars, invited.user_id, design.personAs(c, sys.people.members, invited.user_id, invited.display_name), null)) self.open(c, invited.user_id);
    }
    if (found.banned_count == 0) return;
    ui.key(c, "banned");
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    if (ui.button(c, sys.fmt(c, "Banned users ({d})", .{found.banned_count}), .{ .variant = .ghost, .width = .fill, .size = sys.size(.label), .focusable = true }).clicked) {
        self.bans_open = !self.bans_open;
        c.changed = true;
    }
    if (!self.bans_open) return;
    for (found.banned) |banned| {
        ui.key(c, c.print("ban:{s}", .{banned.user_id}));
        const panel = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer panel.end();
        if (person(c, sys, self.env.?.avatars, banned.user_id, design.personAs(c, sys.people.members, banned.user_id, banned.display_name), null)) self.open(c, banned.user_id);
        if (banned.unban != .denied and self.button(c, sys, sys.t("Unban"), .secondary, true)) {
            self.submit(.bans, banned.user_id, "unban", .{ .unban_user = .{ .room_id = self.env.?.room, .user_id = banned.user_id } });
        }
        self.status(c, sys, .bans, banned.user_id);
    }
}

/// The members of a room but for the user, as a list that builds only the rows near its view.
pub const Others = struct {
    members: []const Inbox.RoomMember,
    /// The place of the user, who has a row above the others.
    me: usize,
    rows: LongList,

    pub const Options = struct {
        /// The box that scrolls.
        box: ui.Div,
        gap: f32 = 0,
        /// The height of a row without its person.
        around: f32,
        /// The member whose row had the keyboard last, by `hashOf`.
        focus: u64,
        /// The one row that shows more, and how high it was in the last frame. It is built wherever it is,
        /// as nothing else knows its height.
        larger: ?struct { user_id: Text, height: ?f32 } = null,
    };

    pub fn init(c: *ui.Context, sys: design.System, members: []const Inbox.RoomMember, me: Text, options: Options) Others {
        const place = for (members, 0..) |member, index| {
            if (std.mem.eql(u8, member.user_id, me)) break index;
        } else members.len;
        var self: Others = .{ .members = members, .me = place, .rows = .{ .heights = &.{}, .gap = options.gap, .from = 0, .to = 0 } };
        const heights = c.alloc().alloc(f32, members.len - @intFromBool(place < members.len)) catch return self;
        const usual = options.around + personHeight(c, sys);
        var kept: std.ArrayList(usize) = .empty;
        for (heights, 0..) |*height, index| {
            const member = self.at(index);
            height.* = usual;
            if (options.larger) |larger| if (std.mem.eql(u8, larger.user_id, member.user_id)) {
                if (larger.height) |known| height.* = known;
                kept.append(c.alloc(), index) catch {};
            };
            if (options.focus != 0 and hashOf(member.user_id) == options.focus) kept.append(c.alloc(), index) catch {};
        }
        self.rows.heights = heights;
        self.rows.keep = kept.items;
        // Layout keeps the offset within the list, which can be shorter than in the last frame. The few
        // things above the rows are lower than what `LongList` builds beyond the view.
        self.rows.from = @min(c.scroll.get(options.box.id()) orelse 0, @max(0, LongList.heightOf(heights, options.gap) - c.size.h));
        self.rows.to = self.rows.from + c.size.h;
        return self;
    }

    pub fn next(self: *Others, c: *ui.Context) ?*const Inbox.RoomMember {
        return self.at(self.rows.next(c) orelse return null);
    }

    fn at(self: *const Others, index: usize) *const Inbox.RoomMember {
        return &self.members[index + @intFromBool(index >= self.me)];
    }
};

/// The height of `person`. Both change together.
fn personHeight(c: *ui.Context, sys: design.System) f32 {
    return @max(28, design.lineHeight(c, sys, .label, .semibold));
}

pub const RoleBadge = struct { label: Text, color: ?u24, icon: ?Client.RoleIcon = null };

/// Maps a role's built-in icon choice to `design.Icon`.
pub fn roleIconKind(kind: Client.RoleIcon) design.Icon {
    return switch (kind) {
        .crown => .crown,
        .shield => .shield,
        .star => .star,
        .bolt => .bolt,
        .check => .check_circle,
        .heart => .heart,
        .flame => .flame,
        .code => .code,
        .pin => .pin,
        .flag => .flag,
    };
}

/// The role of a member who has another than the default one.
pub fn badgeOf(self: *const Moderation, c: *ui.Context, sys: design.System, user_id: Text) ?RoleBadge {
    const found = self.state() orelse return null;
    const power = found.power(user_id) orelse return null;
    const level = power.level orelse return .{ .label = sys.t("Creator"), .color = null, .icon = .crown };
    const role = found.role(level);
    return .{
        .label = roleName(c, sys, found, level),
        .color = if (role) |r| r.color else null,
        .icon = if (role) |r| r.icon else null,
    };
}

fn roleName(c: *ui.Context, sys: design.System, found: *const Client.State, level: i64) Text {
    const role = found.role(level) orelse return c.print("{d}", .{level});
    if (role.name) |name| return design.clipTo(name, Client.max_role_name);
    return switch (level) {
        100 => sys.t("Admin"),
        50 => sys.t("Moderator"),
        else => if (level == defaultLevel(found)) sys.t("User") else c.print("{d}", .{level}),
    };
}

fn defaultLevel(found: *const Client.State) i64 {
    return if (found.levels) |levels| levels.values[@backingInt(Client.Threshold.users_default)] else 0;
}

fn roleDot(c: *ui.Context, sys: design.System, color: ?u24) void {
    var dot = ui.div(c).size(10, 10).roundedFull().border(sys.tokens.outline).borderW(1);
    if (color) |rgb| dot = dot.bg(.hex(rgb));
    dot.end();
}

/// Draws the role's icon when set, otherwise its colored dot.
pub fn roleMark(c: *ui.Context, sys: design.System, color: ?u24, kind: ?Client.RoleIcon, size: f32) void {
    if (kind) |chosen| {
        const tint = if (color != null) sys.roleColor(color) else sys.tokens.on_surface_variant;
        design.icon(c, roleIconKind(chosen), size, tint);
    } else roleDot(c, sys, color);
}

/// Lower than the avatar, as `personHeight` does not know it.
pub fn roleChip(c: *ui.Context, sys: design.System, badge: RoleBadge) void {
    const chip = ui.div(c).row().maxW(136).px(6).py(2).gap(5).itemsCenter().rounded(sys.radius_sm).bg(sys.tokens.surface_high).border(sys.tokens.outline_variant).borderW(1);
    defer chip.end();
    if (badge.icon != null or badge.color != null) roleMark(c, sys, badge.color, badge.icon, 12);
    ui.text(c, badge.label, .{ .size = sys.size(.caption), .weight = .semibold, .color = sys.roleColor(badge.color), .truncate = .ellipsis });
}

/// A row that selects a person. True when it was pressed.
pub fn person(c: *ui.Context, sys: design.System, avatars: *Avatars, user_id: Text, label: Text, role: ?RoleBadge) bool {
    const tk = sys.tokens;
    const row = ui.div(c).row().wFull().gap(10).itemsCenter().control();
    const interaction = c.interact(row.index, .{ .focusable = true });
    const presence = if (avatars.worker) |worker| worker.presenceOf(user_id) else null;
    c.addA11y(row.index, .button, if (presence) |entry| c.print("{s}, {s}", .{ label, sys.tr(Presence.label(entry)) }) else label, "", false, true);
    const avatar = ui.div(c).size(28, 28).rounded(sys.radius).bg(tk.surface_high).center();
    avatars.view(c, avatar, user_id, @import("../Workspace.zig").initial(label), 28, sys.radius, 10);
    if (presence) |entry| Presence.mark(c, sys, entry.presence, 28);
    avatar.end();
    const column = ui.div(c).column().grow().minW(0).gap(1);
    ui.text(c, label, .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
    column.end();
    if (role) |badge| roleChip(c, sys, badge);
    row.end();
    if (interaction.clicked) c.changed = true;
    return interaction.clicked;
}

/// Who can join, for the side panel. The dialog has the rest.
pub fn settings(self: *Moderation, c: *ui.Context, sys: design.System) void {
    if (self.env == null) return;
    const found = self.state();
    const rule = if (found) |st| st.join_rule orelse .unknown else .unknown;
    design.sectionTitle(c, sys, sys.t("Access and settings"));
    const panel = design.sectionCard(c, sys);
    defer panel.end();
    // Other rules carry conditions that switching would lose for good.
    const may = found != null and found.?.set_join_rule != .denied and (rule == .public or rule == .invite);
    {
        // As high without the button, as the state comes late and "Leave room" is below.
        const row = ui.div(c).row().wFull().h(36).itemsCenter().gap(8);
        defer row.end();
        const words = ui.div(c).column().grow().minW(0).gap(2);
        note(c, sys, sys.t("Join rule"));
        ui.text(c, if (found == null) "…" else ruleName(sys, rule), .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
        words.end();
        if (may and self.button(c, sys, if (rule == .invite) sys.t("Make public") else sys.t("Make invite only"), .secondary, true)) {
            self.access = if (rule == .invite) .public else .invite;
        }
    }
    self.status(c, sys, .join_rule, "");
}

/// The rules that the room can have. A click chooses one, and `accessDialog` asks before it is sent.
fn accessCards(self: *Moderation, c: *ui.Context, sys: design.System, st: *const Client.State, compact: bool) void {
    const tk = sys.tokens;
    const env = self.env.?;
    const now = accessOf(st);
    const may = st.set_join_rule != .denied;
    const grid = if (compact) ui.div(c).column().wFull().gap(10) else ui.div(c).row().wFull().itemsStretch().gap(10);
    for (std.enums.values(Client.Access)) |access| {
        const is_now = access == now;
        // Without a Space that lists the room there is nobody to admit.
        if (!is_now and (!access.isKnown(st.version) or access == .spaces and env.parents.len == 0)) continue;
        const title = accessName(sys, access);
        const about: Text = switch (access) {
            .public => sys.t("Anyone can join"),
            .spaces => sys.t("Members of its Space join without an invite"),
            .knock => sys.t("People ask, and someone in the room decides"),
            .invite => sys.t("People need an invite"),
        };
        const is_chosen = access == (self.access orelse now);
        ui.key(c, c.print("access:{t}", .{access}));
        var panel = ui.div(c).column().wFull().p(12).gap(4).rounded(sys.radius).bg(if (is_chosen) tk.surface_high else tk.surface_low).border(if (is_chosen) tk.outline else tk.outline_variant).borderW(1);
        if (may) panel = panel.hover(tk.surface_high).control();
        {
            const head = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer head.end();
            design.radio(c, sys, is_chosen);
            const words = ui.div(c).column().grow().minW(0);
            ui.text(c, title, .{ .size = sys.size(.body), .weight = .semibold, .wrap = true });
            words.end();
        }
        ui.text(c, about, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        panel.end();
        if (!may) continue;
        ui.access.describe(c, panel.index, .{ .role = .button, .label = title, .selected = is_chosen });
        if (c.interact(panel.index, .{ .focusable = true }).clicked and !self.busy()) {
            self.access = if (is_now) null else access;
            c.changed = true;
        }
    }
    grid.end();
    // The other rules admit people that no card describes.
    if (now == null) note(c, sys, sys.fmt(c, "Join rule: {s}", .{ruleName(sys, st.join_rule orelse .unknown)}));
    self.status(c, sys, .join_rule, "");
}

fn accessOf(st: *const Client.State) ?Client.Access {
    return switch (st.join_rule orelse .unknown) {
        .public => .public,
        .restricted => .spaces,
        .knock => .knock,
        .invite => .invite,
        else => null,
    };
}

fn accessName(sys: design.System, access: Client.Access) Text {
    return switch (access) {
        .public => sys.t("Public"),
        .spaces => sys.t("Space members"),
        .knock => sys.t("Ask to join"),
        .invite => sys.t("Invite only"),
    };
}

/// Asks whether to change who can join, once that was chosen. False if there is nothing to ask.
pub fn accessDialog(self: *Moderation, c: *ui.Context, sys: design.System) bool {
    const access = self.access orelse return false;
    const env = self.env orelse return false;
    const st = self.state() orelse {
        self.access = null;
        return false;
    };
    const now = accessOf(st);
    // A sync can take away what was chosen.
    if (st.set_join_rule == .denied or access == now or !access.isKnown(st.version) or access == .spaces and env.parents.len == 0) {
        self.access = null;
        return false;
    }
    const tk = sys.tokens;
    var dialog = Dialog.begin(c, sys, .{ .key = "access-confirm", .title = sys.t("Change who can join?") });
    defer dialog.end();
    {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter().wrapRows(4);
        defer row.end();
        design.badge(c, sys, if (now) |old| accessName(sys, old) else ruleName(sys, st.join_rule orelse .unknown), tk.surface_high, sys.theme.text, tk.outline_variant);
        design.icon(c, if (sys.rtl) .arrow_left else .arrow_right, 14, tk.on_surface_variant);
        design.badge(c, sys, accessName(sys, access), sys.theme.accent, sys.theme.accent_text, null);
    }
    ui.text(c, switch (access) {
        .public => sys.t("Anyone will be able to join, and to read what the history shows to new members."),
        .spaces => sys.t("Members of its Space will be able to join without an invite."),
        .knock => sys.t("People will ask to join, and someone in the room decides. Who is in it stays."),
        .invite => sys.t("Only people with an invite will be able to join. Who is in it stays."),
    }, .{ .size = sys.size(.body), .wrap = true });
    if (now == null or now == .spaces) ui.text(c, sys.t("This replaces who can join now, with its list of Spaces."), .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (ui.button(c, sys.t("Confirm"), .{ .variant = if (access == .public) .danger else .primary, .size = sys.size(.body), .disabled = self.busy(), .focusable = true }).clicked and !self.busy()) {
        self.submit(.join_rule, "", sys.t("change who can join"), .{ .set_join_rule = .{ .room_id = env.room, .rule = access, .spaces = if (access == .spaces) env.parents else &.{} } });
        dialog.closed = true;
    }
    if (dialog.closed) {
        self.access = null;
        c.changed = true;
    }
    return true;
}

/// Who asks to join, with what they wrote.
fn requestsPage(self: *Moderation, c: *ui.Context, sys: design.System, avatars: *Avatars, found: ?*const Client.State) void {
    const tk = sys.tokens;
    const env = self.env.?;
    const st = found orelse return note(c, sys, sys.t("Loading room permissions…"));
    ui.text(c, sys.fmt(c, "Join requests ({d})", .{st.knocks.len}), .{ .size = sys.size(.title), .weight = .semibold });
    if (st.knocks.len == 0) return note(c, sys, sys.t("Nobody asks to join."));
    const may_reject = for (st.knocks) |knock| {
        if (knock.reject != .denied) break true;
    } else false;
    if (st.invite == .denied and !may_reject) note(c, sys, sys.t("You are not allowed to answer these requests."));
    const short = self.knock_reason.text().len <= Client.max_reason;
    if (may_reject) {
        _ = self.field(c, sys, &self.knock_reason, "knock-reason", sys.t("Reason if you reject (optional)"), false);
        note(c, sys, if (short) sys.t("Everyone in the room can see the reason.") else sys.t("The reason is too long."));
    }
    for (st.knocks) |knock| {
        ui.key(c, c.print("knock:{s}", .{knock.user_id}));
        const box = ui.div(c).column().wFull().p(12).gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
        defer box.end();
        if (person(c, sys, avatars, knock.user_id, design.personAs(c, sys.people.members, knock.user_id, knock.display_name), null)) self.open(c, knock.user_id);
        if (knock.reason) |reason| if (reason.len > 0) ui.text(c, design.clipTo(reason, Client.max_reason), .{ .size = sys.size(.label), .wrap = true });
        const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        if (st.invite != .denied and self.button(c, sys, sys.t("Approve"), .primary, true)) {
            self.submit(.knock, knock.user_id, sys.t("approve the request"), .{ .invite_user = .{ .room_id = env.room, .user_id = knock.user_id } });
        }
        if (knock.reject != .denied and self.button(c, sys, sys.t("Reject"), .secondary, short)) {
            const reason = std.mem.trim(u8, self.knock_reason.text(), " \t\r\n");
            self.submit(.knock, knock.user_id, sys.t("reject the request"), .{ .kick_user = .{ .room_id = env.room, .user_id = knock.user_id, .reason = if (reason.len == 0) null else reason } });
        }
        row.end();
        self.status(c, sys, .knock, knock.user_id);
    }
}

/// What a Space has no use for is left out there.
fn advancedPage(self: *Moderation, c: *ui.Context, sys: design.System, room: Inbox.Room, found: ?*const Client.State) void {
    const st = found orelse return note(c, sys, sys.t("Loading room permissions…"));
    if (!self.env.?.is_space) self.historyCards(c, sys, st);
    self.securityAndOptions(c, sys, st, room);
}

fn switchRow(self: *Moderation, c: *ui.Context, sys: design.System, key: Text, title: Text, about: Text, value: bool, enabled: bool) bool {
    ui.key(c, key);
    const clickable = enabled and !self.busy();
    var row = ui.div(c).row().wFull().itemsCenter().gap(12).py(2);
    if (enabled) row = row.control();
    const words = ui.div(c).column().grow().minW(0).gap(2);
    ui.text(c, title, .{ .size = sys.size(.body), .weight = .semibold, .wrap = true });
    note(c, sys, about);
    words.end();
    const it: ?ui.Interaction = if (enabled) c.interact(row.index, .{ .focusable = true }) else null;
    if (enabled) c.addA11y(row.index, .switch_toggle, title, "", value, clickable);
    const t = c.animate(if (it) |hit| hit.id else c.node(row.index).id, 0, if (value) 1 else 0, 16);
    var track = ui.div(c).row().size(40, 24).rounded(12).pl(2 + t * 16).pt(2).bg(c.theme.track.mix(c.theme.success, t));
    if (!clickable) track = track.opacity(0.45);
    ui.div(c).size(20, 20).rounded(10).bg(c.theme.knob).end();
    track.end();
    row.end();
    if (clickable and it != null and it.?.clicked) {
        c.changed = true;
        return true;
    }
    return false;
}

fn securityAndOptions(self: *Moderation, c: *ui.Context, sys: design.System, st: *const Client.State, room: Inbox.Room) void {
    const env = self.env.?;
    const tk = sys.tokens;
    ui.text(c, if (env.is_space) sys.t("Version") else sys.t("Security and options"), .{ .size = sys.size(.title), .weight = .semibold });
    ui.key(c, "security-options");
    const panel = design.sectionCard(c, sys);
    defer panel.end();

    if (!env.is_space) {
        // Guests
        {
            const about = if (st.guests_can_join)
                sys.t("Guest access: people without an account can join, if the room is public.")
            else
                sys.t("Guest access: only people with an account can join.");
            if (self.switchRow(c, sys, "guests-switch", sys.t("Allow guests"), about, st.guests_can_join, st.set_guests != .denied)) {
                self.submit(.guests, "", sys.t("change the guest access"), .{ .set_guest_access = .{ .room_id = env.room, .can_join = !st.guests_can_join } });
            }
            self.status(c, sys, .guests, "");
        }
        design.hLine(c, tk.outline_variant);
        // Encryption
        {
            if (room.encrypted and self.confirm == .encrypt) self.confirm = .none;
            const may = !room.encrypted and st.encrypt != .denied and room.tombstone == null;
            if (!may and self.confirm == .encrypt) self.confirm = .none;
            const about = if (room.encrypted)
                sys.t("Encrypted (cannot be disabled)")
            else
                sys.t("Not encrypted. The servers of the members can read the messages.");
            if (self.switchRow(c, sys, "encryption-switch", sys.t("End-to-end encryption"), about, room.encrypted or self.confirm == .encrypt, may)) {
                self.confirm = if (self.confirm == .encrypt) .none else .encrypt;
            }
            if (self.confirm == .encrypt) {
                const alert = self.warningBox(c, sys);
                defer alert.end();
                warningText(c, sys, sys.t("Once enabled, encryption cannot be turned off in this room."));
                warningText(c, sys, sys.t("Messages from before stay readable for the servers."));
                if (!Inbox.Crypto.enabled) warningText(c, sys, sys.t("This build of Zatrix has no encryption, so you could no longer read or write here."));
                const row = ui.div(c).row().gap(6).wrapRows(6);
                defer row.end();
                if (self.button(c, sys, sys.t("Confirm encryption"), .danger, true)) self.submit(.encryption, "", sys.t("enable encryption"), .{ .enable_encryption = .{ .room_id = env.room } });
                if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.confirm = .none;
            }
            self.status(c, sys, .encryption, "");
        }
        design.hLine(c, tk.outline_variant);
    }

    // Room version
    {
        ui.key(c, "version");
        const may = st.upgrade != .denied and room.tombstone == null and !env.is_space;
        if (!may and self.confirm == .upgrade) self.confirm = .none;
        const row = ui.div(c).row().wFull().itemsCenter().gap(12).py(2);
        const words = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, sys.t("Room version"), .{ .size = sys.size(.body), .weight = .semibold, .wrap = true });
        note(c, sys, if (st.version_name) |name| sys.fmt(c, "Room version {s}", .{design.clip(name)}) else sys.t("Room version unknown"));
        if (room.tombstone != null) note(c, sys, sys.t("This room has been replaced by a newer one."));
        words.end();
        if (may and self.confirm != .upgrade and self.button(c, sys, sys.t("Upgrade room…"), .secondary, true)) {
            self.confirm = .upgrade;
            self.version.set(c.print("{d}", .{nextVersion(st.version)}));
        }
        row.end();
        if (self.confirm == .upgrade) {
            const alert = self.warningBox(c, sys);
            defer alert.end();
            warningText(c, sys, sys.t("Upgrading archives this room and creates a replacement room with the new version."));
            warningText(c, sys, sys.t("This cannot be undone. The other members have to join the new room."));
            _ = self.field(c, sys, &self.version, "version-field", sys.t("New version"), false);
            const version = std.mem.trim(u8, self.version.text(), " \t\r\n");
            const is_valid = isVersion(version);
            if (!is_valid) warningText(c, sys, sys.t("Enter a room version, like 11."));
            const actions = ui.div(c).row().gap(6).wrapRows(6);
            defer actions.end();
            if (self.button(c, sys, sys.t("Confirm upgrade"), .danger, is_valid)) self.submit(.upgrade, "", sys.t("upgrade the room"), .{ .upgrade_room = .{ .room_id = env.room, .version = version } });
            if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.confirm = .none;
        }
        self.status(c, sys, .upgrade, "");
    }
}

fn historyCards(self: *Moderation, c: *ui.Context, sys: design.System, st: *const Client.State) void {
    const tk = sys.tokens;
    ui.text(c, sys.t("Who can read the history"), .{ .size = sys.size(.title), .weight = .semibold });
    const may = st.set_history != .denied;
    // A sync can take away what was chosen.
    if (self.history) |chosen| if (!may or chosen == st.history) {
        self.history = null;
    };
    ui.key(c, "history");
    const grid = ui.div(c).column().wFull().gap(6);
    for (std.enums.values(Client.History)) |value| {
        const is_now = value == st.history;
        // Read only, the current one says it all.
        if (!may and !is_now) continue;
        const title: Text, const about: Text = switch (value) {
            .world_readable => .{ sys.t("Anyone"), sys.t("Also people who are not in the room") },
            .shared => .{ sys.t("All members"), sys.t("New members can read what was written before they joined") },
            .invited => .{ sys.t("Members since they were invited"), sys.t("Nothing from before their invite") },
            .joined => .{ sys.t("Members since they joined"), sys.t("Nothing from before they joined") },
        };
        const is_chosen = value == (self.history orelse st.history);
        ui.key(c, c.print("history:{t}", .{value}));
        var panel = ui.div(c).row().wFull().p(10).gap(8).itemsCenter().rounded(sys.radius).bg(if (is_chosen) tk.surface_high else tk.surface_low).border(if (is_chosen) tk.outline else tk.outline_variant).borderW(1);
        if (may) panel = panel.hover(tk.surface_high).control();
        design.radio(c, sys, is_chosen);
        const words = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, title, .{ .size = sys.size(.body), .weight = .semibold, .wrap = true });
        ui.text(c, about, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        words.end();
        panel.end();
        if (!may) continue;
        ui.access.describe(c, panel.index, .{ .role = .button, .label = title, .selected = is_chosen });
        if (c.interact(panel.index, .{ .focusable = true }).clicked and !self.busy()) {
            self.history = if (is_now) null else value;
            c.changed = true;
        }
    }
    grid.end();
    if (st.history == null) note(c, sys, sys.t("The room has a setting that Zatrix does not know."));
    if (self.history) |value| {
        if (value == .world_readable) ui.text(c, sys.t("Anyone will be able to read new messages, without an account and without joining."), .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
        note(c, sys, sys.t("This is for new messages. What was written before stays as readable as it was."));
        const row = ui.div(c).row().gap(8);
        defer row.end();
        if (self.button(c, sys, sys.t("Save who can read"), if (value == .world_readable) .danger else .primary, true)) {
            self.submit(.history, "", sys.t("change who can read the history"), .{ .set_history_visibility = .{ .room_id = self.env.?.room, .visibility = value } });
        }
        if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.history = null;
    }
    self.status(c, sys, .history, "");
}

fn warningBox(_: *const Moderation, c: *ui.Context, sys: design.System) ui.Div {
    return ui.div(c).column().wFull().p(10).gap(6).rounded(sys.radius).bg(sys.tokens.warning_container).border(sys.tokens.warning).borderW(1);
}

fn warningText(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_warning_container, .wrap = true });
}

/// The version to offer: the next one, but none that is older than what new rooms commonly have.
fn nextVersion(current: ?u8) u8 {
    return @min(12, @max(11, (current orelse 0) + 1));
}

fn isVersion(text: Text) bool {
    if (text.len == 0 or text.len > 32) return false;
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-') return false;
    return true;
}

fn thresholdLabel(sys: design.System, threshold: Client.Threshold) struct { Text, Text } {
    return switch (threshold) {
        .users_default => .{ sys.t("Default user role"), sys.t("The level of everyone without a role of their own") },
        .events_default => .{ sys.t("Send messages"), "" },
        .state_default => .{ sys.t("Change room settings"), sys.t("Settings that have a level of their own keep it") },
        .invite => .{ sys.t("Invite people"), "" },
        .kick => .{ sys.t("Remove people"), "" },
        .ban => .{ sys.t("Ban people"), "" },
        .redact => .{ sys.t("Delete messages of others"), "" },
        .notify_room => .{ sys.t("Notify everyone with @room"), "" },
        .reaction => .{ sys.t("Send reactions"), "" },
        .call_member => .{ sys.t("Join voice and video calls"), "" },
        .room_name => .{ sys.t("Change room name"), "" },
        .room_avatar => .{ sys.t("Change room picture"), "" },
        .room_topic => .{ sys.t("Change room topic"), "" },
        .canonical_alias => .{ sys.t("Change room address"), "" },
        .pinned_events => .{ sys.t("Pin messages"), "" },
        .join_rules => .{ sys.t("Change who can join"), "" },
        .guest_access => .{ sys.t("Change guest access"), "" },
        .history_visibility => .{ sys.t("Change history visibility"), "" },
        .power_levels => .{ sys.t("Change permissions"), "" },
        .encryption => .{ sys.t("Enable encryption"), "" },
        .server_acl => .{ sys.t("Change server access rules"), "" },
        .tombstone => .{ sys.t("Upgrade room"), "" },
        .room_emotes => .{ sys.t("Manage emojis and stickers"), "" },
        .space_child => .{ sys.t("Manage rooms in Space"), "" },
    };
}

const PermissionGroup = struct {
    title: Text,
    items: []const Client.Threshold,
};

fn permissionGroups(sys: design.System, is_space: bool) [4]PermissionGroup {
    return .{
        .{
            .title = sys.t("General permissions"),
            .items = &.{ .users_default, .events_default, .reaction, .notify_room, .call_member },
        },
        .{
            .title = sys.t("Moderation"),
            .items = &.{ .invite, .kick, .ban, .redact, .pinned_events },
        },
        .{
            .title = if (is_space) sys.t("Space settings") else sys.t("Room settings"),
            .items = &.{ .state_default, .room_name, .room_avatar, .room_topic, .canonical_alias, .join_rules, .guest_access, .history_visibility, .room_emotes, .space_child },
        },
        .{
            .title = sys.t("Security and administration"),
            .items = &.{ .power_levels, .encryption, .server_acl, .tombstone },
        },
    };
}

fn levelText(c: *ui.Context, sys: design.System, found: *const Client.State, level: i64) Text {
    const role = found.role(level) orelse return c.print("{d}", .{level});
    if (role.name == null and !isUsual(found, level)) return c.print("{d}", .{level});
    return c.print("{d} · {s}", .{ level, roleName(c, sys, found, level) });
}

/// A whole number that canonical JSON can hold, or null.
fn parseLevel(text: Text) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const digits = trimmed[@intFromBool(std.mem.startsWith(u8, trimmed, "-"))..];
    if (digits.len == 0) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const level = std.fmt.parseInt(i64, trimmed, 10) catch return null;
    return if (level <= Client.max_level and level >= -Client.max_level) level else null;
}

/// Compact summary of how many permissions a level grants.
fn abilitySummary(c: *ui.Context, sys: design.System, levels: Client.Levels, level: i64, is_space: bool) Text {
    var allowed: usize = 0;
    for (thresholds, levels.values) |threshold, needed| {
        if (threshold == .users_default or !threshold.appliesTo(is_space)) continue;
        if (needed <= level) allowed += 1;
    }
    return if (allowed == 0) sys.t("Can only read") else sys.count(c, allowed, "1 permission", "{d} permissions");
}

/// Organized modal listing every permission a role grants or lacks.
pub fn roleInfoDialog(self: *Moderation, c: *ui.Context, sys: design.System) bool {
    const level = self.role_info orelse return false;
    const env = self.env orelse return false;
    const st = self.state() orelse {
        self.role_info = null;
        return false;
    };
    const levels = st.levels orelse {
        self.role_info = null;
        return false;
    };
    const tk = sys.tokens;
    var dialog = Dialog.begin(c, sys, .{
        .key = "role-info-dialog",
        .title = levelText(c, sys, st, level),
        .subtitle = sys.t("Role permissions"),
    });
    defer dialog.end();
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(4);
        defer head.end();
        const role = st.role(level);
        roleMark(c, sys, if (role) |r| r.color else null, if (role) |r| r.icon else null, 15);
        ui.text(c, abilitySummary(c, sys, levels, level, env.is_space), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        if (role) |r| if (r.from_space) |space_title| design.badge(c, sys, sys.fmt(c, "From {s}", .{design.clip(space_title)}), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
    }
    const groups = permissionGroups(sys, env.is_space);
    var allowed_count: usize = 0;
    var denied_count: usize = 0;
    for (groups) |group| for (group.items) |threshold| {
        if (threshold == .users_default or !threshold.appliesTo(env.is_space)) continue;
        if (levels.values[@backingInt(threshold)] <= level) allowed_count += 1 else denied_count += 1;
    };

    ui.text(c, sys.t("Allowed"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
    {
        const panel = design.sectionCard(c, sys);
        defer panel.end();
        if (allowed_count == 0) {
            note(c, sys, sys.t("Can only read"));
        } else {
            var shown: usize = 0;
            for (groups) |group| for (group.items) |threshold| {
                if (threshold == .users_default or !threshold.appliesTo(env.is_space)) continue;
                if (levels.values[@backingInt(threshold)] > level) continue;
                if (shown > 0) design.hLine(c, tk.outline_variant);
                shown += 1;
                const row = ui.div(c).row().wFull().itemsCenter().gap(8);
                defer row.end();
                design.icon(c, .check_circle, 15, tk.success);
                const label = thresholdLabel(sys, threshold)[0];
                ui.text(c, label, .{ .size = sys.size(.body), .wrap = true });
            };
        }
    }

    if (denied_count > 0) {
        ui.text(c, sys.t("Not allowed"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
        const panel = design.sectionCard(c, sys);
        defer panel.end();
        var shown: usize = 0;
        for (groups) |group| for (group.items) |threshold| {
            if (threshold == .users_default or !threshold.appliesTo(env.is_space)) continue;
            const needed = levels.values[@backingInt(threshold)];
            if (needed <= level) continue;
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            const row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
            defer row.end();
            const left = ui.div(c).row().grow().minW(0).itemsCenter().gap(8);
            ui.text(c, thresholdLabel(sys, threshold)[0], .{ .size = sys.size(.body), .color = tk.on_surface_variant, .wrap = true });
            left.end();
            design.badge(c, sys, levelText(c, sys, st, needed), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
        };
    }

    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Close"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed) {
        self.role_info = null;
        c.changed = true;
    }
    return true;
}

/// The names of the levels, which every client that knows them shows.
fn rolesPage(self: *Moderation, c: *ui.Context, sys: design.System, found: ?*const Client.State) void {
    const env = self.env.?;
    ui.text(c, sys.t("Roles"), .{ .size = sys.size(.title), .weight = .semibold });
    const st = found orelse return note(c, sys, sys.t("Loading room permissions…"));
    const levels = st.levels orelse {
        self.role_edit = null;
        return note(c, sys, sys.t("The room's power levels are missing or unreadable, so they cannot be changed."));
    };
    note(c, sys, if (env.is_space)
        sys.t("Roles defined here apply to every room in this Space unless a room sets its own.")
    else
        sys.t("A role is a name for a level. Whoever has a higher level can do all that a lower one can. Some other apps show only the number."));
    ui.key(c, "roles");
    const panel = design.sectionCard(c, sys);
    defer panel.end();
    const may = st.set_roles != .denied;
    if (!may) self.role_edit = null;
    for (st.roles, 0..) |role, i| {
        ui.key(c, c.print("role-row:{d}", .{role.level}));
        const box = ui.div(c).column().wFull().gap(10);
        defer box.end();
        if (i > 0) design.hLine(c, sys.tokens.outline_variant);
        if (self.role_edit) |edit| if (edit.level == role.level) {
            self.roleForm(c, sys, st, levels, role);
            continue;
        };
        const row = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer row.end();
        roleMark(c, sys, role.color, role.icon, 15);
        const words = ui.div(c).column().grow().minW(0).gap(2);
        {
            const title_row = ui.div(c).row().wFull().itemsCenter().gap(6).wrapRows(4);
            defer title_row.end();
            ui.text(c, levelText(c, sys, st, role.level), .{ .size = sys.size(.body), .weight = .semibold, .color = sys.roleColor(role.color), .truncate = .ellipsis });
            if (role.from_space) |space_title| design.badge(c, sys, sys.fmt(c, "From {s}", .{design.clip(space_title)}), sys.tokens.surface_high, sys.tokens.on_surface_variant, sys.tokens.outline_variant);
        }
        note(c, sys, abilitySummary(c, sys, levels, role.level, env.is_space));
        words.end();
        const actions = ui.div(c).row().itemsCenter().gap(6);
        defer actions.end();
        if (design.iconButton(c, c.print("role-info:{d}", .{role.level}), .info, self.role_info == role.level, sys, sys.fmt(c, "Permissions of {s}", .{roleName(c, sys, st, role.level)}))) {
            self.role_info = role.level;
            c.changed = true;
        }
        if (may and self.role_edit == null and self.button(c, sys, sys.t("Edit role"), .secondary, true)) {
            self.role_edit = .{ .level = role.level, .color = role.color, .icon = role.icon };
            self.role_name.set(roleName(c, sys, st, role.level));
        }
    }
    if (self.role_edit) |edit| {
        // A sync can take away the role that is open.
        if (edit.level == null) self.roleForm(c, sys, st, levels, null) else if (st.role(edit.level.?) == null) self.role_edit = null;
    } else if (may and self.button(c, sys, sys.t("New role…"), .secondary, true)) {
        self.role_edit = .{ .level = null, .color = null, .icon = null };
        self.role_name.set("");
        self.role_level.set("");
    }
    self.status(c, sys, .roles, "");
}

fn roleForm(self: *Moderation, c: *ui.Context, sys: design.System, st: *const Client.State, levels: Client.Levels, role: ?Client.Role) void {
    const edit = &self.role_edit.?;
    const room = self.env.?.room;
    ui.key(c, "role-form");
    const box = ui.div(c).column().wFull().gap(8);
    defer box.end();
    _ = self.field(c, sys, &self.role_name, "role-name", sys.t("Name of the role"), false);
    const name = std.mem.trim(u8, self.role_name.text(), " \t\r\n");
    if (name.len > Client.max_role_name) note(c, sys, sys.t("This is too long."));
    const level: ?i64 = if (role) |old| old.level else level: {
        _ = self.field(c, sys, &self.role_level, "role-level", sys.t("Level, like 25"), false);
        if (self.role_level.text().len == 0) break :level null;
        const typed = parseLevel(self.role_level.text());
        const problem: ?Text = if (typed == null)
            sys.t("Enter a whole number.")
        else if (typed.? > levels.own)
            sys.fmt(c, "Your own level is {d}, so you cannot go higher.", .{levels.own})
        else if (st.role(typed.?) != null)
            sys.t("Another role has this level.")
        else
            null;
        if (problem) |text| ui.text(c, text, .{ .size = sys.size(.caption), .color = sys.tokens.@"error", .wrap = true });
        break :level if (problem == null) typed else null;
    };
    if (level) |value| note(c, sys, abilitySummary(c, sys, levels, value, self.env.?.is_space));
    // Icon picker
    {
        note(c, sys, sys.t("Icon"));
        const icon_row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer icon_row.end();
        self.iconChip(c, sys, sys.t("No icon"), null);
        for (std.enums.values(Client.RoleIcon)) |kind| self.iconChip(c, sys, sys.tr(kind.label()), kind);
    }
    // Color picker
    {
        note(c, sys, sys.t("Color"));
        const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer row.end();
        var is_own = true;
        for (design.accent_swatches) |swatch| {
            const rgb: ?u24 = if (swatch.color) |color| @import("../Palette.zig").toHex(color) else null;
            if (rgb == edit.color) is_own = false;
            // The first one stands for none here.
            self.colorChip(c, sys, if (rgb == null) sys.t("No color") else sys.tr(swatch.name), rgb);
        }
        if (OwnColor.chip(c, sys, if (is_own) edit.color else null, edit.picks_color)) {
            edit.picks_color = !edit.picks_color;
            if (edit.color == null) edit.color = 0x2f6fed;
        }
    }
    if (edit.picks_color) if (edit.color) |*rgb| {
        _ = OwnColor.view(c, sys, &self.picker, rgb);
    };
    const row = ui.div(c).row().gap(8).wrapRows(6);
    defer row.end();
    if (self.button(c, sys, sys.t("Save role"), .primary, level != null and name.len > 0 and name.len <= Client.max_role_name)) {
        self.submit(.roles, "", sys.t("save the role"), .{ .describe_role = .{ .room_id = room, .level = level.?, .name = name, .color = edit.color, .icon = edit.icon } });
    }
    if (role) |old| if (old.is_own and self.button(c, sys, if (old.has_space_default) sys.t("Use Space role") else if (isUsual(st, old.level)) sys.t("Use the usual name") else sys.t("Delete role"), .danger, true)) {
        self.submit(.roles, "", sys.t("delete the role"), .{ .forget_role = .{ .room_id = room, .level = old.level } });
    };
    if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.role_edit = null;
    if (role) |old| if (old.is_own and !isUsual(st, old.level) and !old.has_space_default) note(c, sys, sys.t("Who has a deleted role keeps its level."));
}

fn iconChip(self: *Moderation, c: *ui.Context, sys: design.System, label: Text, kind: ?Client.RoleIcon) void {
    const tk = sys.tokens;
    const edit = &(self.role_edit orelse return);
    const is_chosen = edit.icon == kind;
    ui.key(c, if (kind) |k| c.print("role-icon:{s}", .{@tagName(k)}) else "role-icon:none");
    const chip = ui.div(c).row().px(10).py(6).gap(6).itemsCenter().rounded(sys.radius).bg(if (is_chosen) tk.surface_high else tk.surface_low).border(if (is_chosen) tk.outline else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
    if (kind) |k| {
        const tint = if (edit.color != null) sys.roleColor(edit.color) else if (is_chosen) sys.theme.text else tk.on_surface_variant;
        design.icon(c, roleIconKind(k), 14, tint);
    } else if (is_chosen) design.icon(c, .check_circle, 13, sys.theme.text);
    ui.text(c, label, .{ .size = sys.size(.label), .weight = if (is_chosen) .semibold else .medium });
    chip.end();
    ui.access.describe(c, chip.index, .{ .role = .button, .label = label, .selected = is_chosen });
    if (c.interact(chip.index, .{ .focusable = true }).clicked) {
        edit.icon = kind;
        c.changed = true;
    }
}

/// Whether the role is there without a name of the room.
fn isUsual(st: *const Client.State, level: i64) bool {
    return level == 100 or level == 50 or level == defaultLevel(st);
}

fn colorChip(self: *Moderation, c: *ui.Context, sys: design.System, label: Text, color: ?u24) void {
    const tk = sys.tokens;
    const edit = &(self.role_edit orelse return);
    const is_chosen = edit.color == color;
    ui.key(c, c.print("role-color:{?x}", .{color}));
    const chip = ui.div(c).row().px(10).py(6).gap(6).itemsCenter().rounded(sys.radius).bg(if (is_chosen) tk.surface_high else tk.surface_low).border(if (is_chosen) tk.outline else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
    if (is_chosen) design.icon(c, .check_circle, 13, sys.theme.text);
    roleDot(c, sys, color);
    ui.text(c, label, .{ .size = sys.size(.label), .weight = if (is_chosen) .semibold else .medium });
    chip.end();
    ui.access.describe(c, chip.index, .{ .role = .button, .label = label, .selected = is_chosen });
    if (c.interact(chip.index, .{ .focusable = true }).clicked) {
        edit.color = color;
        c.changed = true;
    }
}

/// The level that each action needs.
fn permissionsPage(self: *Moderation, c: *ui.Context, sys: design.System, found: ?*const Client.State) void {
    const tk = sys.tokens;
    const env = self.env.?;
    const st = found orelse {
        ui.text(c, sys.t("Permissions"), .{ .size = sys.size(.title), .weight = .semibold });
        return note(c, sys, sys.t("Loading room permissions…"));
    };
    const now = st.levels orelse {
        self.levels = null;
        ui.text(c, sys.t("Permissions"), .{ .size = sys.size(.title), .weight = .semibold });
        return note(c, sys, sys.t("The room's power levels are missing or unreadable, so they cannot be changed."));
    };
    const may = st.set_levels != .denied;
    if (!may) self.levels = null;
    {
        const head = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8).wrapRows(6);
        defer head.end();
        ui.text(c, sys.t("Permissions"), .{ .size = sys.size(.title), .weight = .semibold });
        if (self.levels == null and may and self.button(c, sys, sys.t("Edit permissions"), .secondary, true)) {
            self.levels = now;
            for (&self.level_fields, now.values) |*buffer, value| buffer.set(c.print("{d}", .{value}));
        }
    }
    note(c, sys, sys.t("The level that someone needs for each of these. Users have 0, moderators 50 and admins 100."));
    var changes: [thresholds.len]Client.LevelChange = undefined;
    var changed: usize = 0;
    var is_valid = true;
    // Validate first so both top and bottom Save buttons reflect the current state.
    if (self.levels) |base| {
        for (thresholds, 0..) |threshold, i| {
            if (!threshold.appliesTo(env.is_space)) continue;
            const old = base.values[i];
            if (old > now.own) continue;
            const typed = parseLevel(self.level_fields[i].text());
            if (typed == null or (typed.? != old and typed.? > now.own)) {
                is_valid = false;
            } else if (typed.? != old) {
                changes[changed] = .{ .threshold = threshold, .level = typed.? };
                changed += 1;
            }
        }
    }
    if (self.levels != null) {
        ui.key(c, "perm-actions-top");
        const row = ui.div(c).row().gap(8);
        if (self.button(c, sys, sys.t("Save permissions"), .primary, is_valid and changed > 0)) {
            self.submit(.levels, "", sys.t("change the permissions"), .{ .set_power_levels = .{ .room_id = env.room, .changes = changes[0..changed] } });
        }
        if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.levels = null;
        row.end();
    }
    self.status(c, sys, .levels, "");
    for (permissionGroups(sys, env.is_space), 0..) |group, gi| {
        var visible: usize = 0;
        for (group.items) |threshold| visible += @intFromBool(threshold.appliesTo(env.is_space));
        if (visible == 0) continue;
        ui.key(c, c.print("perm-group:{d}", .{gi}));
        const section = ui.div(c).column().wFull().gap(8);
        defer section.end();
        ui.text(c, group.title, .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
        const panel = design.sectionCard(c, sys);
        defer panel.end();
        var shown: usize = 0;
        for (group.items) |threshold| {
            if (!threshold.appliesTo(env.is_space)) continue;
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            const i = @backingInt(threshold);
            const label, const about = thresholdLabel(sys, threshold);
            ui.key(c, c.print("level:{t}", .{threshold}));
            const row = ui.div(c).row().wFull().itemsCenter().gap(10);
            defer row.end();
            const words = ui.div(c).column().grow().minW(0).gap(2);
            ui.text(c, label, .{ .size = sys.size(.body), .weight = .medium, .wrap = true });
            if (about.len > 0) note(c, sys, about);
            const base = self.levels orelse {
                words.end();
                ui.text(c, levelText(c, sys, st, now.values[i]), .{ .size = sys.size(.label), .weight = .semibold });
                continue;
            };
            const old = base.values[i];
            // Nobody changes what is above them.
            if (old > now.own) {
                words.end();
                ui.text(c, levelText(c, sys, st, old), .{ .size = sys.size(.label), .weight = .semibold });
                continue;
            }
            const typed = parseLevel(self.level_fields[i].text());
            const problem: ?Text = if (typed == null) sys.t("Enter a whole number.") else if (typed.? != old and typed.? > now.own) sys.fmt(c, "Your own level is {d}, so you cannot go higher.", .{now.own}) else null;
            if (problem) |text| ui.text(c, text, .{ .size = sys.size(.caption), .color = tk.@"error", .wrap = true });
            words.end();
            const box = ui.div(c).w(110);
            _ = self.field(c, sys, &self.level_fields[i], @tagName(threshold), label, false);
            box.end();
        }
    }
    if (self.levels != null) {
        ui.key(c, "perm-actions-bottom");
        const row = ui.div(c).row().gap(8);
        if (self.button(c, sys, sys.t("Save permissions"), .primary, is_valid and changed > 0)) {
            self.submit(.levels, "", sys.t("change the permissions"), .{ .set_power_levels = .{ .room_id = env.room, .changes = changes[0..changed] } });
        }
        if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.levels = null;
        row.end();
    }
}

fn ruleName(sys: design.System, rule: @import("matrix").community_events.JoinRule) Text {
    return switch (rule) {
        .public => sys.t("Public"),
        .invite => sys.t("Invite only"),
        .knock => sys.t("Knock"),
        .restricted, .knock_restricted => sys.t("Restricted"),
        .private => sys.t("Private"),
        .unknown => sys.t("Unknown"),
    };
}

fn textSetting(self: *Moderation, c: *ui.Context, sys: design.System, control: Control, current: Text, allowed: @import("matrix").permissions.Decision) void {
    ui.key(c, c.print("set-{t}", .{control}));
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    const label: Text, const buffer, const limit: usize, const what: Text = switch (control) {
        .name => .{ sys.t("Name"), &self.name, Client.max_name, sys.t("rename the room") },
        .topic => .{ sys.t("Topic"), &self.topic, Client.max_topic, sys.t("set the topic") },
        .address => .{ sys.t("Address"), &self.address, Client.max_name, sys.t("set the address") },
        else => unreachable,
    };
    if (allowed == .denied) return note(c, sys, c.print("{s}: {s}", .{ label, if (current.len == 0) sys.t("none") else design.clip(current) }));
    const index = std.mem.findScalar(Control, &texts, control).?;
    const now = hashOf(current);
    if (self.kept[index] != now) {
        // What is being typed stays.
        if (self.kept[index] == null or hashOf(self.typedOf(index)) == self.kept[index]) buffer.set(current);
        self.kept[index] = now;
        self.sent[index] = null;
    }
    ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium });
    const entered = self.field(c, sys, buffer, c.print("{t}-field", .{control}), if (control == .address) "#name:server" else label, control == .topic);
    if (control == .address) note(c, sys, sys.t("People can find and join the room by it. It is on your homeserver."));
    const typed = hashOf(self.typedOf(index));
    if (typed != now and typed != self.sent[index]) {
        const lower: Text = switch (control) {
            .name => sys.t("name"),
            .topic => sys.t("topic"),
            else => sys.t("address"),
        };
        const short = buffer.text().len <= limit;
        if (!short) note(c, sys, sys.t("This is too long."));
        const row = ui.div(c).row().gap(6);
        defer row.end();
        if (self.button(c, sys, sys.fmt(c, "Save {s}", .{lower}), .primary, short) or entered and short and !self.busy()) {
            const room = self.env.?.room;
            self.submit(control, "", what, switch (control) {
                .name => .{ .set_room_name = .{ .room_id = room, .name = buffer.text() } },
                .topic => .{ .set_room_topic = .{ .room_id = room, .topic = buffer.text() } },
                else => .{ .set_room_address = .{ .room_id = room, .address = std.mem.trim(u8, buffer.text(), " ") } },
            });
        }
        // The next frame takes over what the server has.
        if (self.button(c, sys, sys.t("Cancel"), .ghost, true)) self.kept[index] = null;
    }
    self.status(c, sys, control, "");
}

/// The picture of the room or Space, which everyone who sees it can see.
fn avatarSetting(self: *Moderation, c: *ui.Context, sys: design.System, st: *const Client.State, room: Inbox.Room) void {
    const env = self.env.?;
    ui.key(c, "set-avatar");
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    const row = ui.div(c).row().wFull().itemsCenter().gap(14);
    env.avatars.space(c, sys, st.avatar_url, room.title, 64);
    const column = ui.div(c).column().grow().gap(6);
    note(c, sys, if (st.avatar_url == null) sys.t("Picture: none") else sys.t("Picture"));
    if (st.set_avatar != .denied) {
        const buttons = ui.div(c).row().wFull().gap(6).wrapRows(6);
        if (self.button(c, sys, sys.t("Change picture…"), .secondary, true)) self.pickPicture();
        if (st.avatar_url != null and self.button(c, sys, sys.t("Remove picture"), .ghost, true)) {
            self.submit(.avatar, "", sys.t("remove the picture"), .{ .remove_room_avatar = .{ .room_id = env.room } });
        }
        buttons.end();
        if (room.encrypted) note(c, sys, sys.t("The messages here are encrypted, but the picture is not. Anyone who sees the room can see it, and so can the servers."));
        note(c, sys, sys.tr(picture_note));
    }
    column.end();
    row.end();
    self.status(c, sys, .avatar, "");
}

fn pickPicture(self: *Moderation) void {
    const picked = nanoui.dialog.open(gpa, .{ .title = i18n.mark("Choose a picture"), .files = true, .multiple = false }) catch {
        self.drop();
        self.notice = .{ .control = .avatar, .text = i18n.mark("The dialog to open files is not available on this system.") };
        return;
    };
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(gpa, paths);
    if (paths.len > 0) self.setPicture(paths[0]);
}

/// Uploads a picture for the room that is shown.
pub fn setPicture(self: *Moderation, path: Text) void {
    const env = self.env orelse return;
    self.submit(.avatar, "", i18n.mark("change the picture"), .{ .set_room_avatar = .{ .room_id = env.room, .path = path } });
}

/// Forgets what was not sent, as its dialog closes.
pub fn leave(self: *Moderation) void {
    self.select(null);
    self.access = null;
    self.history = null;
    self.levels = null;
    self.role_edit = null;
    self.role_info = null;
    self.forgetTexts();
}

/// The dialog about the picture, name, access, members and bans of the room or Space. True once the
/// user wants it gone.
pub fn view(self: *Moderation, c: *ui.Context, sys: design.System, room: Inbox.Room, user_id: Text) bool {
    const env = self.env orelse return true;
    const avatars = env.avatars;
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;

    // What is open over or in the pages goes first.
    const is_layered = self.confirm != .none or self.access != null or self.role_info != null or self.history != null or self.levels != null or self.role_edit != null or self.member != null or self.isEdited() or (self.full_tab == .packs and env.packs.form != .none);
    if (is_layered and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        if (!self.escape()) _ = env.packs.escape();
        c.changed = true;
    }
    var dialog = Dialog.begin(c, sys, .{
        .key = "moderation",
        .title = if (env.is_space) sys.t("Space settings") else sys.t("Room settings"),
        .subtitle = design.clip(room.title),
        .size = .wide,
        .busy = self.busy(),
        .scroll = false,
    });
    defer dialog.end();
    // The card of a user is over it.
    if (self.member != null or self.access != null or self.role_info != null) ui.access.hide(c, dialog.backdrop.index);

    const found = self.state();
    const waiting = if (found) |st| st.knocks.len else 0;
    // The page stays while the user is on it.
    const has_requests = waiting > 0 or self.full_tab == .requests;
    const requests_label = if (waiting > 0) sys.fmt(c, "Join requests ({d})", .{waiting}) else sys.t("Join requests");
    const advanced_label: Text = if (env.is_space) sys.t("Version") else sys.t("History and encryption");
    if (compact) {
        const tabs_bar = ui.div(c).row().wFull().px(10).py(8).gap(6).wrapRows(6).bg(tk.surface_low);
        if (design.tabButton(c, "mod-m-gen", sys.t("Name, topic and access"), self.full_tab == .general, sys)) self.full_tab = .general;
        if (design.tabButton(c, "mod-m-adv", advanced_label, self.full_tab == .advanced, sys)) self.full_tab = .advanced;
        if (design.tabButton(c, "mod-m-mem", sys.t("Members and roles"), self.full_tab == .members, sys)) self.full_tab = .members;
        if (design.tabButton(c, "mod-m-roles", sys.t("Roles"), self.full_tab == .roles, sys)) self.full_tab = .roles;
        if (design.tabButton(c, "mod-m-perm", sys.t("Permissions"), self.full_tab == .permissions, sys)) self.full_tab = .permissions;
        if (design.tabButton(c, "mod-m-packs", sys.t("Emojis and stickers"), self.full_tab == .packs, sys)) self.full_tab = .packs;
        if (has_requests and design.tabButton(c, "mod-m-req", requests_label, self.full_tab == .requests, sys)) self.full_tab = .requests;
        if (design.tabButton(c, "mod-m-ban", sys.t("Banned users"), self.full_tab == .banned, sys)) {
            self.full_tab = .banned;
            self.bans_open = true;
        }
        tabs_bar.end();
        design.hLine(c, tk.outline_variant);
    }

    ui.key(c, "mod-body");
    const body = ui.div(c).row().wFull().grow().bg(sys.theme.background);

    if (!compact) {
        const nav = ui.div(c).column().w(230).hFull().bg(tk.surface_low).p(10).gap(4);
        const tab_items = [_]struct { tab: FullTab, label: Text, icon: design.Icon }{
            .{ .tab = .general, .label = sys.t("Name, topic and access"), .icon = .shield },
            .{ .tab = .advanced, .label = advanced_label, .icon = .lock },
            .{ .tab = .members, .label = sys.t("Members and roles"), .icon = .users },
            .{ .tab = .roles, .label = sys.t("Roles"), .icon = .star },
            .{ .tab = .permissions, .label = sys.t("Permissions"), .icon = .settings },
            .{ .tab = .packs, .label = sys.t("Emojis and stickers"), .icon = .smile },
            .{ .tab = .requests, .label = requests_label, .icon = .inbox },
            .{ .tab = .banned, .label = sys.t("Banned users"), .icon = .eye_off },
        };
        for (tab_items) |it| {
            if (it.tab == .requests and !has_requests) continue;
            ui.key(c, c.print("mod-nav:{s}", .{@tagName(it.tab)}));
            const active = self.full_tab == it.tab;
            var item = ui.div(c).row().wFull().px(10).py(8).gap(9).itemsCenter().rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).hover(tk.surface_high).control();
            if (active) item = item.border(tk.outline_variant).borderW(1);
            design.icon(c, it.icon, 15, if (active) sys.theme.text else tk.on_surface_variant);
            ui.text(c, it.label, .{ .size = sys.size(.label), .weight = if (active) .semibold else .medium, .color = if (active) sys.theme.text else tk.on_surface_variant, .truncate = .ellipsis });
            item.end();
            ui.access.describe(c, item.index, .{ .role = .tab, .label = it.label, .selected = active });
            if (c.interact(item.index, .{ .focusable = true }).clicked) {
                self.full_tab = it.tab;
                if (it.tab == .banned) self.bans_open = true;
                c.changed = true;
            }
        }
        ui.spacer(c);
        design.hLine(c, tk.outline_variant);
        const foot = ui.div(c).column().wFull().pt(8).gap(2);
        ui.text(c, design.clip(room.title), .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
        foot.end();
        nav.end();
        design.vLine(c, tk.outline_variant);
    }

    const scroll = ui.div(c).column().grow().hFull().scrollY().p(if (compact) 14 else 24).gap(20);
    const inner = ui.div(c).column().wFull().maxW(780).gap(20);

    switch (self.full_tab) {
        .packs => env.packs.view(c, sys, .{
            .io = env.io,
            .worker = env.worker,
            .room_id = room.id,
            .is_space = env.is_space,
            .packs = room.packs,
            .global_packs = env.worker.rooms.packs,
            .may_change = if (found) |st| st.set_packs != .denied else null,
        }),
        .general => {
            ui.text(c, sys.t("Name and topic"), .{ .size = sys.size(.title), .weight = .semibold });
            if (found) |st| {
                const id_card = design.sectionCard(c, sys);
                self.avatarSetting(c, sys, st, room);
                design.hLine(c, tk.outline_variant);
                self.textSetting(c, sys, .name, st.name, st.set_name);
                design.hLine(c, tk.outline_variant);
                self.textSetting(c, sys, .topic, st.topic, st.set_topic);
                design.hLine(c, tk.outline_variant);
                self.textSetting(c, sys, .address, st.address, st.set_address);
                id_card.end();

                ui.text(c, sys.t("Who can join"), .{ .size = sys.size(.title), .weight = .semibold });
                self.accessCards(c, sys, st, compact);
            } else {
                const panel = design.sectionCard(c, sys);
                ui.text(c, sys.t("Loading room permissions…"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
                panel.end();
            }
        },
        .members => {
            const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            ui.text(c, sys.t("Members and roles"), .{ .size = sys.size(.title), .weight = .semibold });
            ui.text(c, sys.count(c, @max(1, room.members.len), "1 active member", "{d} active members"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
            top.end();

            const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
            {
                const self_row = ui.div(c).column().wFull().p(12).gap(6);
                if (person(c, sys, avatars, user_id, sys.t("You (signed in)"), self.badgeOf(c, sys, user_id))) self.open(c, user_id);
                self_row.end();
                if (ContextMenu.asked(c, self_row)) |at| self.person_menu.open(c, user_id, at);
            }
            // A line and the padding.
            var shown: Others = .init(c, sys, room.members, user_id, .{ .box = scroll, .around = 1 + 2 * 12, .focus = self.list_focus });
            while (shown.next(c)) |member| {
                ui.key(c, c.print("fline:{s}", .{member.user_id}));
                design.hLine(c, tk.outline_variant);
                ui.key(c, c.print("fmem:{s}", .{member.user_id}));
                const mrow = ui.div(c).column().wFull().p(12).gap(6);
                if (person(c, sys, avatars, member.user_id, design.personName(c, room.members, member.user_id), self.badgeOf(c, sys, member.user_id))) self.open(c, member.user_id);
                mrow.end();
                if (ContextMenu.asked(c, mrow)) |at| self.person_menu.open(c, member.user_id, at);
                if (LongList.hasFocus(c, mrow.index)) self.list_focus = hashOf(member.user_id);
            }
            table.end();
        },
        .advanced => self.advancedPage(c, sys, room, found),
        .roles => self.rolesPage(c, sys, found),
        .permissions => self.permissionsPage(c, sys, found),
        .requests => self.requestsPage(c, sys, avatars, found),
        .banned => {
            ui.text(c, sys.t("Banned users"), .{ .size = sys.size(.title), .weight = .semibold });
            if (found) |st| {
                const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
                if (st.banned.len == 0) {
                    const empty = ui.div(c).wFull().p(16);
                    ui.text(c, if (st.banned_count > 0) sys.t("Loading banned users…") else sys.t("No banned users in this room."), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
                    empty.end();
                } else {
                    for (st.banned, 0..) |banned, i| {
                        if (i > 0) design.hLine(c, tk.outline_variant);
                        ui.key(c, c.print("fban:{s}", .{banned.user_id}));
                        const row = ui.div(c).row().wFull().p(12).itemsCenter().justifyBetween().gap(10);
                        const who = ui.div(c).column().grow().minW(0);
                        if (person(c, sys, avatars, banned.user_id, design.personAs(c, room.members, banned.user_id, banned.display_name), null)) self.open(c, banned.user_id);
                        who.end();
                        if (banned.unban != .denied and self.button(c, sys, sys.t("Unban"), .secondary, true)) {
                            self.submit(.bans, banned.user_id, "unban", .{ .unban_user = .{ .room_id = self.env.?.room, .user_id = banned.user_id } });
                        }
                        row.end();
                        self.status(c, sys, .bans, banned.user_id);
                    }
                }
                table.end();
            } else {
                const panel = design.sectionCard(c, sys);
                ui.text(c, sys.t("Loading banned users…"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
                panel.end();
            }
        },
    }

    inner.end();
    scroll.end();
    body.end();

    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Close"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    return dialog.closed;
}
