//! The dialogs that make a room or a Space, join a room by its address, and list rooms in a Space.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const Create = @This();
const Access = Inbox.Moderation.Access;
const Failure = Inbox.Action.Failure.Kind;
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Kind = enum { room, space, join, add_rooms };

is_open: bool = false,
kind: Kind = .room,
/// Where a new room or the added ones go. Null is no Space.
space: ?[]u8 = null,
name: ui.TextBuffer = .{},
topic: ui.TextBuffer = .{},
address: ui.TextBuffer = .{},
access: Access = .invite,
encrypted: bool = true,
/// The user sent the form, so an empty field is wrong too.
tried: bool = false,
running: ?u64 = null,
failure: ?Failure = null,
/// The room that opens once the sync delivers it.
made: ?[]u8 = null,
/// A new room goes into its Space.
linking: ?u64 = null,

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
    if (self.made) |id| gpa.free(id);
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
        for (self.buffers()) |buffer| buffer.set("");
        self.kind = kind;
        self.access = if (kind == .room and space != null) .spaces else .invite;
        self.encrypted = true;
        self.tried = false;
        self.failure = null;
    }
    self.is_open = true;
    if (self.kind == .join) self.address.focus() else self.name.focus();
}

pub fn close(self: *Create, c: *ui.Context) void {
    self.is_open = false;
    // Whoever closed it is somewhere else by then.
    if (self.made) |id| gpa.free(id);
    self.made = null;
    c.changed = true;
}

pub const Completion = union(enum) {
    /// Not from here, or one that others handle too.
    other,
    /// The caller frees the action.
    handled,
    /// The new room is there, but not in its Space. The ID lives as long as the action.
    unlinked: struct { room: Text, kind: Failure },
};

pub fn complete(self: *Create, worker: *Inbox.Worker, action: *const Inbox.Action) Completion {
    const outcome = action.outcome.?;
    if (self.linking == action.id) {
        self.linking = null;
        return if (outcome == .failed) .{ .unlinked = .{ .room = action.request.link_child.room_id, .kind = outcome.failed.kind } } else .other;
    }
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
    if (self.kind == .room) if (self.space) |space| {
        self.linking = worker.submit(.{ .link_child = .{ .space_id = space, .room_id = id, .linked = true } });
        if (self.linking == null) return .{ .unlinked = .{ .room = id, .kind = .internal } };
    };
    return .handled;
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
            .room => if (space) |s| c.print("New room in {s}", .{design.clip(s.title)}) else "New room",
            .space => "New Space",
            .join => "Join a room",
            .add_rooms => c.print("Add rooms to {s}", .{design.clip(space.?.title)}),
        },
        .subtitle = switch (self.kind) {
            .room => null,
            .space => "A Space keeps rooms and people together.",
            .join => "With the address or the ID that someone gave you.",
            .add_rooms => "Rooms you are in. Private chats are not listed.",
        },
        .size = if (self.kind == .add_rooms) .medium else .compact,
        .busy = busy,
        .failure = if (self.failure) |kind| c.print("{s}: {s}.", .{ switch (self.kind) {
            .room => "Could not create the room",
            .space => "Could not create the Space",
            .join => "Could not join the room",
            .add_rooms => "Could not change the Space",
        }, kind.text() }) else null,
    });
    defer dialog.end();
    const send = switch (self.kind) {
        .add_rooms => return self.viewRooms(c, sys, env, space.?, &dialog),
        .join => self.viewAddress(c, sys),
        .room, .space => self.viewForm(c, sys, space != null),
    };
    if (!env.is_live) ui.text(c, "This is a preview. Sign in to create and join rooms.", .{ .size = 12, .color = sys.tokens.on_surface_variant, .wrap = true });

    dialog.footer(c, sys);
    if (ui.button(c, "Cancel", .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) dialog.closed = true;
    const label: Text = switch (self.kind) {
        .room => if (busy) "Creating…" else if (space != null) "Create in this Space" else "Create room",
        .space => if (busy) "Creating…" else "Create Space",
        .join => if (busy) "Joining…" else "Join room",
        .add_rooms => unreachable,
    };
    const clicked = ui.button(c, label, .{ .variant = .primary, .size = 13, .disabled = busy or !env.is_live, .focusable = true }).clicked;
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
    if (name.len > Inbox.Moderation.max_name) return "This name is too long.";
    return if (name.len == 0 and self.tried) "Enter a name." else null;
}

fn topicProblem(self: *const Create) ?Text {
    return if (trimmed(&self.topic).len > Inbox.Moderation.max_topic) "This topic is too long." else null;
}

fn addressProblem(self: *const Create) ?Text {
    // Not while it is still being typed.
    if (!self.tried) return null;
    const address = trimmed(&self.address);
    if (matrix.RoomAlias.parse(address)) |_| return null else |_| {}
    if (matrix.RoomId.parse(address)) |_| return null else |_| {}
    return "Enter an address like #room:example.org, or a room ID like !abc:example.org.";
}

fn request(self: *const Create, a: std.mem.Allocator, space: ?Inbox.Space, me: Text) !Inbox.Action.Request {
    if (self.kind == .join) return .{ .join_room = .{ .room = trimmed(&self.address) } };
    const topic = trimmed(&self.topic);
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
    return Dialog.field(c, sys, &self.address, "Address or room ID", "#room:example.org", self.addressProblem());
}

/// The form of a room or a Space. True once it is sent with Enter.
fn viewForm(self: *Create, c: *ui.Context, sys: design.System, in_space: bool) bool {
    const by_name = Dialog.field(c, sys, &self.name, "Name", if (self.kind == .space) "Space name" else "Room name", self.nameProblem());
    const by_topic = Dialog.field(c, sys, &self.topic, "Topic (optional)", "What it is about", self.topicProblem());
    {
        const group = ui.div(c).column().wFull().gap(6);
        defer group.end();
        ui.text(c, "Who can join", .{ .size = sys.scaleFont(12), .weight = .medium });
        const pills = ui.div(c).row().wFull().gap(6).wrapRows(6);
        for ([_]struct { Access, Text }{ .{ .spaces, "Members of this Space" }, .{ .invite, "Invited people" }, .{ .public, "Everyone" } }) |choice| {
            if (choice[0] == .spaces and !in_space) continue;
            if (design.filterPill(c, c.print("new-access:{t}", .{choice[0]}), choice[1], self.access == choice[0], sys)) self.access = choice[0];
        }
        pills.end();
    }
    if (self.kind == .room and Inbox.Crypto.enabled) {
        const group = ui.div(c).column().wFull().gap(4);
        defer group.end();
        _ = ui.checkbox(c, "Enable end-to-end encryption", &self.encrypted);
        ui.text(c, "It cannot be turned off later.", .{ .size = 11, .color = sys.tokens.on_surface_variant });
    }
    return by_name or by_topic;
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
        design.lockOr(c, sys, room.encrypted, .tag, 14);
        const title = ui.div(c).column().grow().minW(0);
        ui.text(c, design.clip(room.title), .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
        title.end();
        const add = ui.button(c, "Add", .{ .variant = .secondary, .size = 12, .disabled = self.running != null or !env.is_live, .focusable = true });
        if (add.clicked) {
            self.running = env.worker.submit(.{ .link_child = .{ .space_id = space.id, .room_id = room.id, .linked = true } });
            self.failure = if (self.running == null) .internal else null;
            c.changed = true;
        }
    }
    if (shown == 0) ui.text(c, "All of your rooms are in this Space.", .{ .size = 13, .color = tk.on_surface_variant });
    dialog.footer(c, sys);
    if (ui.button(c, "Done", .{ .variant = .primary, .size = 13, .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed) self.close(c);
}
