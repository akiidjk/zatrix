//! The dialogs that make a room or a Space, join a room by its address, and list rooms in a Space.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const DeepLink = @import("../client/DeepLink.zig");
const picture_note = @import("Moderation.zig").picture_note;
const Rtc = @import("../calls/RtcIntegration.zig");
const RtcLobby = @import("RtcLobby.zig");
const Create = @This();
const Access = Inbox.Moderation.Access;
const Failure = Inbox.Action.Failure.Kind;
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Kind = enum {
    room,
    /// A room for its voice and video call.
    call,
    space,
    join,
    add_rooms,
    add_spaces,
};

is_open: bool = false,
kind: Kind = .room,
/// Where a new room or the added ones go. Null is no Space.
space: ?[]u8 = null,
/// The tag of the user's own section that a new room goes into.
section: ?[]u8 = null,
name: ui.TextBuffer = .{},
topic: ui.TextBuffer = .{},
address: ui.TextBuffer = .{},
/// The link that filled `address`. It knows servers to join through.
link: DeepLink.Pending = .{},
access: Access = .invite,
encrypted: bool = true,
/// The user sent the form, so an empty field is wrong too.
tried: bool = false,
running: ?u64 = null,
failure: ?Failure = null,
/// The room that opens once the sync delivers it.
made: ?[]u8 = null,
/// A new room or Space goes into its parent Space.
linking: ?u64 = null,
linking_is_space: bool = false,
/// The file with the picture of a new room or Space, uploaded once that is there.
picture: ?[]u8 = null,
/// This system has no dialog to choose one.
cannot_pick: bool = false,
/// The uploads of those pictures.
uploads: std.AutoHashMapUnmanaged(u64, void) = .empty,

pub const Env = struct {
    worker: *Inbox.Worker,
    rooms: []const Inbox.Room,
    spaces: []const Inbox.Space,
    /// For the servers that a new room names.
    me: Text,
    /// There is a server.
    is_live: bool,
};

pub fn deinit(self: *Create) void {
    for (self.buffers()) |buffer| buffer.deinit();
    if (self.space) |id| gpa.free(id);
    if (self.section) |tag| gpa.free(tag);
    if (self.made) |id| gpa.free(id);
    if (self.picture) |path| gpa.free(path);
    self.uploads.deinit(gpa);
    self.* = .{};
}

pub fn buffers(self: *Create) [3]*ui.TextBuffer {
    return .{ &self.name, &self.topic, &self.address };
}

/// Opens an empty form, or the one that still waits for its answer.
pub fn open(self: *Create, c: *ui.Context, kind: Kind, space: ?Text) void {
    c.changed = true;
    if (self.running == null) {
        const copy = if (space) |id| gpa.dupe(u8, id) catch return else null;
        if (self.space) |id| gpa.free(id);
        self.space = copy;
        if (self.section) |tag| gpa.free(tag);
        self.section = null;
        for (self.buffers()) |buffer| buffer.set("");
        self.kind = kind;
        self.access = if ((kind == .room or kind == .call or kind == .space) and space != null) .spaces else .invite;
        self.encrypted = true;
        self.tried = false;
        self.failure = null;
        self.setPicture(null);
        self.cannot_pick = false;
        self.link.clear();
    }
    self.is_open = true;
    if (self.kind == .join) self.address.focus() else self.name.focus();
}

/// Opens the form for a room in one of the user's own sections.
pub fn openIn(self: *Create, c: *ui.Context, tag: Text) void {
    const is_free = self.running == null;
    self.open(c, .room, null);
    if (is_free) self.section = gpa.dupe(u8, tag) catch null;
}

/// Opens the form for the room of a link. The user still has to confirm it.
pub fn openLink(self: *Create, c: *ui.Context, link: Text, room: Text) void {
    self.open(c, .join, null);
    self.address.set(room);
    self.link.hold(link);
}

pub fn close(self: *Create, c: *ui.Context) void {
    self.is_open = false;
    // Whoever closed it is somewhere else by then.
    if (self.made) |id| gpa.free(id);
    self.made = null;
    if (self.running == null) self.setPicture(null);
    c.changed = true;
}

/// Chooses the file for a new room or Space, or none.
pub fn setPicture(self: *Create, path: ?Text) void {
    const copy = if (path) |p| gpa.dupe(u8, p) catch return else null;
    if (self.picture) |old| gpa.free(old);
    self.picture = copy;
}

fn pickPicture(self: *Create) void {
    const picked = nanoui.dialog.open(gpa, .{ .title = i18n.mark("Choose a picture"), .files = true, .multiple = false }) catch {
        self.cannot_pick = true;
        return;
    };
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(gpa, paths);
    if (paths.len > 0) self.setPicture(paths[0]);
}

pub const Completion = union(enum) {
    /// Not from here, or one that others handle too.
    other,
    /// The caller frees the action.
    handled,
    /// The new room or Space is there, but not in its Space. The ID lives as long as the action.
    unlinked: struct { room: Text, is_space: bool, kind: Failure },
    /// The new room or Space is there, but without the chosen picture.
    without_picture: Failure,
};

pub fn complete(self: *Create, worker: *Inbox.Worker, action: *const Inbox.Action) Completion {
    const outcome = action.outcome.?;
    if (self.linking == action.id) {
        self.linking = null;
        return if (outcome == .failed) .{ .unlinked = .{ .room = action.request.link_child.room_id, .is_space = self.linking_is_space, .kind = outcome.failed.kind } } else .other;
    }
    if (self.uploads.remove(action.id)) return if (outcome == .failed) .{ .without_picture = outcome.failed.kind } else .handled;
    if (self.running != action.id) return .other;
    self.running = null;
    if (outcome == .failed) {
        self.failure = outcome.failed.kind;
        // Also after it was closed, as the reason shows here.
        self.is_open = true;
        return .handled;
    }
    if (outcome != .room_id) return .other;
    const id = outcome.room_id;
    if (self.is_open) self.made = gpa.dupe(u8, id) catch null;
    if (self.made == null) self.is_open = false;
    // Of the two that can go wrong, the link says more: without it the room is hard to find.
    var result: Completion = if (self.sendPicture(worker, id)) .handled else .{ .without_picture = .internal };
    if (self.kind == .room or self.kind == .call or self.kind == .space) if (self.space) |space| {
        self.linking_is_space = self.kind == .space;
        self.linking = worker.submit(.{ .link_child = .{ .space_id = space, .room_id = id, .linked = true } });
        if (self.linking == null) result = .{ .unlinked = .{ .room = id, .is_space = self.linking_is_space, .kind = .internal } };
    };
    // A refused one leaves the room among the others, where it can be moved.
    if (self.kind == .room) if (self.section) |tag| {
        _ = worker.submit(.{ .set_tag = .{ .room_id = id, .tag = tag, .on = true } });
    };
    return result;
}

/// Uploads the chosen picture for the new room `id`. False if it could not be queued.
fn sendPicture(self: *Create, worker: *Inbox.Worker, id: Text) bool {
    if (self.kind == .join) return true;
    const path = self.picture orelse return true;
    // While the dialog waits for the room it still shows the choice.
    defer if (!self.is_open) self.setPicture(null);
    self.uploads.ensureUnusedCapacity(gpa, 1) catch return false;
    self.uploads.putAssumeCapacity(worker.submit(.{ .set_room_avatar = .{ .room_id = id, .path = path } }) orelse return false, {});
    return true;
}

/// The room or Space that was made or joined, once the sync delivered it. The caller frees it.
pub fn arrived(self: *Create, rooms: []const Inbox.Room, spaces: []const Inbox.Space) ?struct { id: []u8, is_space: bool } {
    const id = self.made orelse return null;
    const is_space = for (spaces) |space| {
        if (std.mem.eql(u8, space.id, id)) break true;
    } else false;
    const is_here = is_space or for (rooms) |room| {
        if (std.mem.eql(u8, room.id, id)) break true;
    } else false;
    if (!is_here) return null;
    self.made = null;
    return .{ .id = id, .is_space = is_space };
}

pub fn view(self: *Create, c: *ui.Context, sys: design.System, env: Env) void {
    const space: ?Inbox.Space = if (self.space) |id| for (env.spaces) |space| {
        if (space.can_add and std.mem.eql(u8, space.id, id)) break space;
        // It was left, or its rooms are not for this user to change any more.
    } else return self.close(c) else null;
    const busy = self.running != null or self.made != null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "create",
        .title = switch (self.kind) {
            .room => if (space) |s| sys.fmt(c, "New room in {s}", .{design.clip(s.title)}) else sys.t("New room"),
            .call => if (space) |s| sys.fmt(c, "New voice and video room in {s}", .{design.clip(s.title)}) else sys.t("New voice and video room"),
            .space => if (space) |s| sys.fmt(c, "New sub-space in {s}", .{design.clip(s.title)}) else sys.t("New Space"),
            .join => sys.t("Join a room"),
            .add_rooms => sys.fmt(c, "Add rooms to {s}", .{design.clip(space.?.title)}),
            .add_spaces => sys.fmt(c, "Add Spaces to {s}", .{design.clip(space.?.title)}),
        },
        .subtitle = switch (self.kind) {
            .room => null,
            .call => sys.t("Its call is always there. Everyone in the room can join it."),
            .space => if (space != null) sys.t("Groups rooms inside this Space as a collapsible category.") else sys.t("A Space keeps rooms and people together."),
            .join => sys.t("With the address or the ID that someone gave you."),
            .add_rooms => sys.t("Rooms you are in. Private chats are not listed."),
            .add_spaces => sys.t("Spaces you are in that can be placed under this Space."),
        },
        .size = if (self.kind == .add_rooms or self.kind == .add_spaces) .medium else .compact,
        .busy = busy,
        .failure = if (self.failure) |kind| c.print("{s}: {s}.", .{ switch (self.kind) {
            .room, .call => sys.t("Could not create the room"),
            .space => sys.t("Could not create the Space"),
            .join => sys.t("Could not join the room"),
            .add_rooms, .add_spaces => sys.t("Could not change the Space"),
        }, sys.tr(kind.text()) }) else null,
    });
    defer dialog.end();
    const send = switch (self.kind) {
        .add_rooms => return self.viewRooms(c, sys, env, space.?, &dialog),
        .add_spaces => return self.viewSpaces(c, sys, env, space.?, &dialog),
        .join => self.viewAddress(c, sys),
        .room, .call, .space => self.viewForm(c, sys, space != null, busy),
    };
    if (!env.is_live) ui.text(c, sys.t("This is a preview. Sign in to create and join rooms."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });

    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    const label: Text = switch (self.kind) {
        .room, .call => if (busy) sys.t("Creating…") else if (space != null) sys.t("Create in this Space") else sys.t("Create room"),
        .space => if (busy) sys.t("Creating…") else if (space != null) sys.t("Create sub-space") else sys.t("Create Space"),
        .join => if (busy) sys.t("Joining…") else sys.t("Join room"),
        .add_rooms, .add_spaces => unreachable,
    };
    const clicked = ui.button(c, label, .{ .variant = .primary, .size = sys.size(.body), .disabled = busy or !env.is_live, .focusable = true }).clicked;
    if (dialog.closed) return self.close(c);
    if (busy or !env.is_live or !(send or clicked)) return;
    c.changed = true;
    self.tried = true;
    if (self.kind == .join) {
        if (self.addressProblem() != null) return self.address.focus();
    } else {
        if (self.nameProblem() != null) return self.name.focus();
        if (self.topicProblem() != null) return self.topic.focus();
    }
    self.failure = null;
    self.running = env.worker.submit(self.request(c.alloc(), space, env.me) catch null orelse {
        self.failure = .internal;
        return;
    });
    if (self.running == null) self.failure = .internal;
}

fn trimmed(buffer: *const ui.TextBuffer) Text {
    return std.mem.trim(u8, buffer.text(), " \t\r\n");
}

fn nameProblem(self: *const Create) ?Text {
    const name = trimmed(&self.name);
    if (name.len > Inbox.Moderation.max_name) return i18n.mark("This name is too long.");
    return if (name.len == 0 and self.tried) i18n.mark("Enter a name.") else null;
}

fn topicProblem(self: *const Create) ?Text {
    return if (trimmed(&self.topic).len > Inbox.Moderation.max_topic) i18n.mark("This topic is too long.") else null;
}

fn addressProblem(self: *const Create) ?Text {
    // Not while it is still being typed.
    if (!self.tried) return null;
    var buffer: [4 * DeepLink.max_len]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    if (self.destination(fixed.allocator()) != null) return null;
    if (DeepLink.isLink(trimmed(&self.address))) return i18n.mark("This is not a link to a room.");
    return i18n.mark("Enter an address like #room:example.org, or a room ID like !abc:example.org.");
}

/// The room that the user typed, or the one of the link they pasted. `a` is an arena.
fn destination(self: *const Create, a: std.mem.Allocator) ?matrix.rooms.JoinRequest {
    const address = trimmed(&self.address);
    if (DeepLink.isLink(address)) return joinOf(a, address);
    if (self.link.get()) |text| if (joinOf(a, text)) |link| if (std.mem.eql(u8, link.room, address)) return link;
    if (matrix.RoomAlias.parse(address)) |_| return .{ .room = address } else |_| {}
    if (matrix.RoomId.parse(address)) |_| return .{ .room = address } else |_| {}
    return null;
}

fn joinOf(a: std.mem.Allocator, text: Text) ?matrix.rooms.JoinRequest {
    const link = DeepLink.parse(a, text) catch return null;
    return if (link.target == .room) .{ .room = link.target.room, .via = link.via } else null;
}

fn request(self: *const Create, a: std.mem.Allocator, space: ?Inbox.Space, me: Text) !Inbox.Action.Request {
    if (self.kind == .join) return .{ .join_room = self.destination(a) orelse return error.InvalidAddress };
    const topic = trimmed(&self.topic);
    // It has no encryption, as a call could not have it yet.
    if (self.kind == .call) return .{ .create_room = .{
        .options = try Rtc.createRequest(a, .{
            .name = trimmed(&self.name),
            .topic = if (topic.len > 0) topic else null,
            .access = self.access,
            .space_id = if (space) |s| s.id else null,
            .user_id = me,
        }),
        .encrypted = false,
    } };
    return .{
        .create_room = .{
            .options = .{
                .name = trimmed(&self.name),
                .topic = if (topic.len > 0) topic else null,
                .preset = if (self.access == .public) .public_chat else .private_chat,
                .creation_content = if (self.kind == .space) matrix.rooms.space_creation_content else null,
                .initial_state = if (space) |s| try initialState(a, self.access, s.id, me) else &.{},
            },
            // A Space holds no messages, so it is never encrypted.
            .encrypted = self.kind == .room and self.encrypted and Inbox.Crypto.enabled,
        },
    };
}

/// The state that a new room of a Space starts with.
fn initialState(a: std.mem.Allocator, access: Access, space_id: Text, me: Text) ![]const Text {
    const via = [_]Text{Inbox.serverOf(me)};
    const parent = try std.json.Stringify.valueAlloc(a, .{ .type = "m.space.parent", .state_key = space_id, .content = .{ .via = &via, .canonical = true } }, .{});
    if (access != .spaces) return a.dupe(Text, &.{parent});
    const rule = try std.fmt.allocPrint(a, "{{\"type\":\"m.room.join_rules\",\"state_key\":\"\",\"content\":{s}}}", .{try Inbox.Moderation.accessContent(a, .spaces, &.{space_id})});
    return a.dupe(Text, &.{ parent, rule });
}

fn viewAddress(self: *Create, c: *ui.Context, sys: design.System) bool {
    // A link chooses the servers, so the user sees them before they are asked.
    defer if (self.destination(c.alloc())) |room| if (room.via.len > 0) {
        const servers = std.mem.join(c.alloc(), ", ", room.via) catch "";
        ui.text(c, sys.fmt(c, "Joins through {s}", .{design.clipTo(servers, 300)}), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
    };
    return Dialog.field(c, sys, &self.address, sys.t("Address, room ID or link"), "#room:example.org", if (self.addressProblem()) |text| sys.tr(text) else null);
}

/// The form of a room or a Space. True once it is sent with Enter.
fn viewForm(self: *Create, c: *ui.Context, sys: design.System, in_space: bool, busy: bool) bool {
    const by_name = Dialog.field(c, sys, &self.name, sys.t("Name"), if (self.kind == .space) sys.t("Space name") else sys.t("Room name"), if (self.nameProblem()) |text| sys.tr(text) else null);
    const by_topic = Dialog.field(c, sys, &self.topic, sys.t("Topic (optional)"), sys.t("What it is about"), if (self.topicProblem()) |text| sys.tr(text) else null);
    {
        const group = ui.div(c).column().wFull().gap(6);
        defer group.end();
        ui.text(c, sys.t("Who can join"), .{ .size = sys.size(.label), .weight = .medium });
        const first = @intFromBool(!in_space);
        const names = [_]Text{ sys.t("Members of this Space"), sys.t("Invited people"), sys.t("Everyone") };
        const values = [_]Access{ .spaces, .invite, .public };
        var index = std.mem.findScalar(Access, values[first..], self.access) orelse 0;
        if (design.segmented(c, sys, names[first..], &index)) self.access = values[first + index];
    }
    self.viewPicture(c, sys, busy);
    if (self.kind == .room and Inbox.Crypto.enabled) {
        const group = ui.div(c).column().wFull().gap(4);
        defer group.end();
        _ = design.checkbox(c, sys, sys.t("Enable end-to-end encryption"), &self.encrypted);
        ui.text(c, sys.t("It cannot be turned off later."), .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant });
    }
    if (self.kind == .call) RtcLobby.note(c, sys, "new-call-security", .shield, sys.t("Calls and messages in this room are not end-to-end encrypted yet. The servers can hear, see and read them."), .warning);
    return by_name or by_topic;
}

fn viewPicture(self: *Create, c: *ui.Context, sys: design.System, busy: bool) void {
    const tk = sys.tokens;
    ui.key(c, "new-picture");
    const group = ui.div(c).column().wFull().gap(6);
    defer group.end();
    ui.text(c, sys.t("Picture (optional)"), .{ .size = sys.size(.label), .weight = .medium });
    if (self.picture) |path| ui.text(c, design.clip(std.fs.path.basename(path)), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
    {
        const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer row.end();
        const label: Text = if (self.picture == null) sys.t("Choose picture…") else sys.t("Change picture…");
        if (ui.button(c, label, .{ .variant = .secondary, .size = sys.size(.label), .disabled = busy, .focusable = true }).clicked and !busy) {
            self.pickPicture();
            c.changed = true;
        }
        if (self.picture != null and ui.button(c, sys.t("Remove picture"), .{ .variant = .ghost, .size = sys.size(.label), .disabled = busy, .focusable = true }).clicked and !busy) {
            self.setPicture(null);
            c.changed = true;
        }
    }
    if (self.cannot_pick) ui.text(c, sys.t("The dialog to open files is not available on this system."), .{ .size = sys.size(.caption), .color = tk.warning, .wrap = true });
    ui.text(c, sys.tr(picture_note), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
}

/// The rooms that the Space could take. It stays open, to add several.
fn viewRooms(self: *Create, c: *ui.Context, sys: design.System, env: Env, space: Inbox.Space, dialog: *Dialog) void {
    const tk = sys.tokens;
    var shown: usize = 0;
    for (env.rooms) |room| {
        // A private chat is nobody else's business.
        if (space.lists(room.id) or room.direct_user != null) continue;
        shown += 1;
        ui.key(c, c.print("add:{s}", .{room.id}));
        const row = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer row.end();
        design.roomIcon(c, sys, false, room.is_call, 14);
        const title = ui.div(c).column().grow().minW(0);
        ui.text(c, design.clip(room.title), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        if (room.encrypted) ui.access.describe(c, title.index, .{ .role = .static_text, .label = c.print("{s}{s}", .{ design.clip(room.title), sys.t(", Encrypted") }) });
        title.end();
        const add = ui.button(c, sys.t("Add"), .{ .variant = .secondary, .size = sys.size(.label), .disabled = self.running != null or !env.is_live, .focusable = true });
        if (add.clicked) {
            self.running = env.worker.submit(.{ .link_child = .{ .space_id = space.id, .room_id = room.id, .linked = true } });
            self.failure = if (self.running == null) .internal else null;
            c.changed = true;
        }
    }
    if (shown == 0) ui.text(c, sys.t("All of your rooms are in this Space."), .{ .size = sys.size(.body), .color = tk.on_surface_variant });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Done"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed) self.close(c);
}

/// The Spaces that can be placed under `space` without creating a cycle. It stays open, to add several.
fn viewSpaces(self: *Create, c: *ui.Context, sys: design.System, env: Env, space: Inbox.Space, dialog: *Dialog) void {
    const tk = sys.tokens;
    var shown: usize = 0;
    for (env.spaces) |other| {
        if (std.mem.eql(u8, other.id, space.id) or space.lists(other.id) or Inbox.Space.reachesSpace(env.spaces, other.id, space.id)) continue;
        shown += 1;
        ui.key(c, c.print("add-space:{s}", .{other.id}));
        const row = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer row.end();
        design.icon(c, .spaces, 14, tk.on_surface_variant);
        const title = ui.div(c).column().grow().minW(0);
        ui.text(c, design.clip(other.title), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        title.end();
        const add = ui.button(c, sys.t("Add"), .{ .variant = .secondary, .size = sys.size(.label), .disabled = self.running != null or !env.is_live, .focusable = true });
        if (add.clicked) {
            self.running = env.worker.submit(.{ .link_child = .{ .space_id = space.id, .room_id = other.id, .linked = true } });
            self.failure = if (self.running == null) .internal else null;
            c.changed = true;
        }
    }
    if (shown == 0) ui.text(c, sys.t("No other Spaces can be added here."), .{ .size = sys.size(.body), .color = tk.on_surface_variant });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Done"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed) self.close(c);
}
