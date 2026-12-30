//! The dialog that invites people to a room or a Space, one after the other.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const PeopleSearch = @import("PeopleSearch.zig");
const Invite = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Where to. Null while it is closed.
room: ?[]u8 = null,
search: PeopleSearch = .{},
/// What became of the invites since it opened, by user.
sent: std.StringHashMapUnmanaged(State) = .empty,

const State = union(enum) { running: u64, done, failed: Inbox.Action.Failure.Kind };

pub const Env = struct {
    people: PeopleSearch.Env,
    /// The room or Space.
    here: Inbox.Room,
    /// Who may do what there. Null until the worker checked it.
    rights: ?*const Inbox.Moderation.State,
};

pub fn deinit(self: *Invite) void {
    self.forget();
    self.search.deinit();
}

fn forget(self: *Invite) void {
    if (self.room) |id| gpa.free(id);
    self.room = null;
    var keys = self.sent.keyIterator();
    while (keys.next()) |key| gpa.free(key.*);
    self.sent.clearAndFree(gpa);
}

pub fn open(self: *Invite, c: *ui.Context, room_id: Text) void {
    const copy = gpa.dupe(u8, room_id) catch return;
    self.forget();
    self.room = copy;
    self.search.open("");
    c.changed = true;
}

pub fn close(self: *Invite, c: *ui.Context) void {
    self.forget();
    self.search.close();
    c.changed = true;
}

/// Takes the answer to a request of this. False for any other action, which the caller keeps.
pub fn complete(self: *Invite, action: *Inbox.Action) bool {
    if (self.search.complete(action)) return true;
    if (action.request != .invite_user) return false;
    const state = self.sent.getPtr(action.request.invite_user.user_id) orelse return false;
    if (state.* != .running or state.running != action.id) return false;
    state.* = if (action.outcome.? == .failed) .{ .failed = action.outcome.?.failed.kind } else .done;
    action.deinit();
    return true;
}

fn send(self: *Invite, worker: *Inbox.Worker, user_id: Text) void {
    const entry = self.sent.getOrPut(gpa, user_id) catch return;
    if (!entry.found_existing) entry.key_ptr.* = gpa.dupe(u8, user_id) catch {
        self.sent.removeByPtr(entry.key_ptr);
        return;
    };
    entry.value_ptr.* = if (worker.submit(.{ .invite_user = .{ .room_id = self.room.?, .user_id = user_id } })) |id| .{ .running = id } else .{ .failed = .internal };
}

pub fn view(self: *Invite, c: *ui.Context, sys: design.System, env: Env) void {
    const tk = sys.tokens;
    var dialog = Dialog.begin(c, sys, .{ .key = "invite", .title = sys.t("Invite people"), .subtitle = design.clip(env.here.title), .scroll = false });
    defer dialog.end();
    const may = env.rights == null or env.rights.?.invite != .denied;

    // Copied, as the field can move its text.
    const q = c.print("{s}", .{std.mem.trim(u8, self.search.query.text(), " \t")});
    var submitted = false;
    {
        const top = ui.div(c).column().wFull().p(14).gap(10);
        defer top.end();
        submitted = ui.textField(c, &self.search.query, .{ .label = sys.t("Invite people"), .placeholder = sys.t("Name or @user:server"), .width = .fill, .size = sys.size(.body) }).submitted;
        if (!may) ui.text(c, sys.t("You are not allowed to invite people here."), .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
    }
    design.hLine(c, tk.outline_variant);

    const result: PeopleSearch.Result = self.search.look(c, env.people, q) catch .{ .is_exact = false };
    {
        const list = ui.div(c).column().wFull().maxH(@max(120, @min(380, c.size.h - 300))).scrollY().p(6).gap(2);
        defer list.end();
        for (result.people) |person| {
            const picked = self.row(c, sys, env, person, may);
            if (picked or submitted and result.isMeant(person, q) and may and self.isFree(env, person.user_id)) self.send(env.people.worker, person.user_id);
        }
        if (self.search.emptyText(sys, result, q)) |text| {
            const box = ui.div(c).wFull().p(10);
            ui.text(c, text, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
            box.end();
        }
    }
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Done"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed) self.close(c);
}

const Place = enum { none, member, invited };

fn placeOf(env: Env, user_id: Text) Place {
    for (env.here.members) |member| if (std.mem.eql(u8, member.user_id, user_id)) return .member;
    if (env.rights) |rights| for (rights.invited) |member| if (std.mem.eql(u8, member.user_id, user_id)) return .invited;
    return .none;
}

/// Whether an invite makes sense, also after one that failed.
fn isFree(self: *const Invite, env: Env, user_id: Text) bool {
    if (placeOf(env, user_id) != .none) return false;
    return if (self.sent.get(user_id)) |state| state == .failed else true;
}

/// True if the user wants to invite them.
fn row(self: *const Invite, c: *ui.Context, sys: design.System, env: Env, person: PeopleSearch.Person, may: bool) bool {
    const tk = sys.tokens;
    ui.key(c, c.print("inv:{s}", .{person.user_id}));
    const box = ui.div(c).column().wFull().px(10).py(6).gap(4).rounded(sys.radius);
    defer box.end();
    const state = self.sent.get(person.user_id);
    const place = placeOf(env, person.user_id);
    var clicked = false;
    {
        const line = ui.div(c).row().wFull().gap(10).itemsCenter();
        defer line.end();
        PeopleSearch.viewPerson(c, sys, env.people.avatars, person);
        const said: ?Text = if (place == .member) sys.t("Member") else if (place == .invited) sys.t("Invited") else if (state) |s| switch (s) {
            .running => sys.t("Inviting…"),
            .done => sys.t("Invited"),
            .failed => null,
        } else null;
        if (said) |text| ui.text(c, text, .{ .size = sys.size(.label), .weight = .medium, .color = tk.on_surface_variant }) else {
            const button = ui.div(c).row().h(28).px(12).itemsCenter().rounded(sys.radius).bg(sys.theme.accent).opacity(if (may) 1 else 0.45);
            defer button.end();
            const name = design.clip(person.display_name orelse person.user_id);
            ui.access.describe(c, button.index, .{ .role = .button, .label = sys.fmt(c, "Invite {s}", .{name}), .enabled = may });
            ui.text(c, sys.t("Invite"), .{ .size = sys.size(.label), .weight = .semibold, .color = sys.theme.accent_text });
            if (may) clicked = c.interact(button.hover(sys.theme.accent_hover).control().index, .{ .focusable = true }).clicked;
        }
    }
    if (state) |s| if (s == .failed) ui.text(c, sys.fmt(c, "Could not {s}: {s}", .{ sys.t("invite them"), sys.tr(s.failed.text()) }), .{ .size = sys.size(.caption), .color = tk.warning, .wrap = true });
    if (clicked) c.changed = true;
    return clicked;
}
