//! The dialog that starts a direct chat, with people of the shared rooms and of the homeserver.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const NewMessage = @This();
const PeopleSearch = @import("PeopleSearch.zig");
const Text = []const u8;
const gpa = std.heap.c_allocator;

is_open: bool = false,
search: PeopleSearch = .{},
/// The chat that is being created, and its room until the sync delivers it.
starting: ?u64 = null,
created: ?[]u8 = null,
failure: ?Inbox.Action.Failure.Kind = null,

pub const Env = struct {
    people: PeopleSearch.Env,
    can_encrypt: bool,
};

pub fn deinit(self: *NewMessage) void {
    self.search.deinit();
    if (self.created) |id| gpa.free(id);
    self.* = .{};
}

pub fn open(self: *NewMessage, c: *ui.Context, text: Text) void {
    self.is_open = true;
    self.failure = null;
    self.search.open(text);
    c.changed = true;
}

pub fn close(self: *NewMessage, c: *ui.Context) void {
    self.is_open = false;
    self.search.close();
    c.changed = true;
}

/// The chat with `user_id` that is open already. One that the other left would reach nobody.
pub fn existing(rooms: []const Inbox.Room, user_id: Text) ?Inbox.Room {
    for (rooms) |room| if (room.direct_user) |other| {
        if (!room.direct_left and std.mem.eql(u8, other, user_id)) return room;
    };
    return null;
}

pub fn start(self: *NewMessage, worker: *Inbox.Worker, user_id: Text, encrypted: bool) void {
    if (self.starting != null) return;
    self.failure = null;
    self.starting = worker.submit(.{ .start_direct = .{ .user_id = user_id, .encrypted = encrypted } });
    if (self.starting == null) self.failure = .internal;
}

/// Takes the answer to a request of this. False for any other action, which the caller keeps.
pub fn complete(self: *NewMessage, action: *Inbox.Action) bool {
    if (self.search.complete(action)) return true;
    // Of a search that nobody waits for any more.
    if (action.request == .search_people) {
        action.deinit();
        return true;
    }
    const outcome = action.outcome.?;
    if (action.request == .start_direct) {
        if (self.starting == action.id) self.starting = null;
        switch (outcome) {
            .room_id => |id| {
                if (self.created) |old| gpa.free(old);
                self.created = gpa.dupe(u8, id) catch null;
            },
            .failed => |failure| {
                // Also where the chat was started from somewhere else, as the reason shows here.
                if (!self.is_open) self.search.query.set(action.request.start_direct.user_id);
                self.is_open = true;
                self.failure = failure.kind;
            },
            else => {},
        }
    } else return false;
    action.deinit();
    return true;
}

/// The new chat once the sync delivered it. The caller frees it.
pub fn arrived(self: *NewMessage, rooms: []const Inbox.Room) ?[]u8 {
    const id = self.created orelse return null;
    for (rooms) |room| if (std.mem.eql(u8, room.id, id)) {
        self.created = null;
        return id;
    };
    return null;
}

/// Returns the chosen user. The slice lives as long as the frame.
pub fn view(self: *NewMessage, c: *ui.Context, sys: design.System, env: Env) ?Text {
    const tk = sys.tokens;
    const dialog = Dialog.begin(c, sys, .{ .key = "new-message", .title = sys.t("New message"), .busy = self.starting != null, .scroll = false });
    defer dialog.end();
    if (dialog.closed) self.close(c);

    // Copied, as the field can move its text.
    const q = c.print("{s}", .{std.mem.trim(u8, self.search.query.text(), " \t")});
    var submitted = false;
    {
        const top = ui.div(c).column().wFull().p(14).gap(10);
        defer top.end();
        submitted = ui.textField(c, &self.search.query, .{ .placeholder = sys.t("Name or @user:server"), .width = .fill, .size = sys.size(.body) }).submitted;
        if (!env.can_encrypt) ui.text(c, sys.t("End-to-end encryption is not available here, so the server can read a new chat."), .{ .size = sys.size(.caption), .color = tk.warning, .wrap = true });
        if (self.failure) |kind| ui.text(c, switch (kind) {
            .forbidden => sys.t("The homeserver does not allow this chat."),
            .offline, .network => sys.t("Could not start the chat. Check the connection and try again."),
            .rate_limited => sys.t("Too many requests. Wait a moment and try again."),
            else => sys.t("Could not start the chat. Check the ID and try again."),
        }, .{ .size = sys.size(.label), .color = tk.@"error", .wrap = true });
    }
    design.hLine(c, tk.outline_variant);
    const result = self.search.look(c, env.people, q) catch return null;

    var chosen: ?Text = null;
    const list = ui.div(c).column().wFull().maxH(@max(120, @min(380, c.size.h - 260))).scrollY().p(6).gap(2);
    defer list.end();
    for (result.people) |person| {
        const picked = row(c, sys, env.people.avatars, person);
        if (self.starting == null and (picked or (submitted and result.isMeant(person, q)))) chosen = c.print("{s}", .{person.user_id});
    }
    if (if (self.starting != null) sys.t("Starting the chat…") else self.search.emptyText(sys, result, q)) |text| {
        const box = ui.div(c).wFull().p(10);
        ui.text(c, text, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
        box.end();
    }
    return chosen;
}

fn row(c: *ui.Context, sys: design.System, avatars: *@import("Avatars.zig"), person: PeopleSearch.Person) bool {
    ui.key(c, c.print("nm:{s}", .{person.user_id}));
    const box = ui.div(c).row().wFull().px(10).py(6).gap(10).itemsCenter().rounded(sys.radius).hover(sys.tokens.surface_high).control();
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = true });
    c.addA11y(box.index, .button, sys.fmt(c, "Message {s}", .{design.clip(person.display_name orelse person.user_id)}), "", false, true);
    PeopleSearch.viewPerson(c, sys, avatars, person);
    return hit.clicked;
}
