//! The dialog that starts a direct chat, with people of the shared rooms and of the homeserver.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const NewMessage = @This();
const Person = @import("../client/Direct.zig").Person;
const Text = []const u8;
const gpa = std.heap.c_allocator;

const max_shown = 50;
/// How long a text rests before the homeserver is asked about it.
const rest_ms = 350;

is_open: bool = false,
query: ui.TextBuffer = .{},
/// Hash of the text in the last frame, and when it changed.
typed: u64 = 0,
typed_at: std.Io.Timestamp = .zero,
/// Hash of the text that `found` or `searching` is about.
asked: u64 = 0,
searching: ?u64 = null,
/// Owns the people it brought.
found: ?Inbox.Action = null,
/// The chat that is being created, and its room until the sync delivers it.
starting: ?u64 = null,
created: ?[]u8 = null,
failure: ?Inbox.Action.Failure.Kind = null,

pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    avatars: *Avatars,
    me: Text,
    rooms: []const Inbox.Room,
    can_encrypt: bool,
};

pub fn deinit(self: *NewMessage) void {
    self.drop();
    self.query.deinit();
    if (self.created) |id| gpa.free(id);
    self.* = .{};
}

fn drop(self: *NewMessage) void {
    if (self.found) |*action| action.deinit();
    self.found = null;
    self.searching = null;
    self.asked = 0;
}

pub fn open(self: *NewMessage, c: *ui.Context, text: Text) void {
    self.drop();
    self.is_open = true;
    self.failure = null;
    self.query.set(text);
    self.query.focus();
    c.changed = true;
}

pub fn close(self: *NewMessage, c: *ui.Context) void {
    self.is_open = false;
    self.drop();
    self.query.set("");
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
    const outcome = action.outcome.?;
    if (action.request == .search_people) {
        if (self.searching == action.id) {
            self.searching = null;
            if (outcome == .people) {
                if (self.found) |*old| old.deinit();
                self.found = action.*;
                return true;
            }
        }
    } else if (action.request == .start_direct) {
        if (self.starting == action.id) self.starting = null;
        switch (outcome) {
            .room_id => |id| {
                if (self.created) |old| gpa.free(old);
                self.created = gpa.dupe(u8, id) catch null;
            },
            .failed => |failure| {
                // Also where the chat was started from somewhere else, as the reason shows here.
                if (!self.is_open) self.query.set(action.request.start_direct.user_id);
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

fn validId(text: Text) bool {
    _ = matrix.UserId.parseHistorical(text) catch return false;
    return true;
}

/// Returns the chosen user. The slice lives as long as the frame.
pub fn view(self: *NewMessage, c: *ui.Context, sys: design.System, env: Env) ?Text {
    const tk = sys.tokens;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    ui.key(c, "new-message");
    const backdrop = ui.div(c).fixed().sizeFull().bg(ui.Color.black.alpha(0.55)).layer(10).itemsCenter().pt(80).px(16).occlude();
    defer backdrop.end();
    const beside = c.interact(backdrop.index, .{}).clicked;
    const modal = ui.div(c).column().w(@min(460, c.size.w - 32)).rounded(design.radii.md).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip().occlude();
    defer modal.end();

    // Copied, as the field can move its text.
    const q = c.print("{s}", .{std.mem.trim(u8, self.query.text(), " \t")});
    var submitted = false;
    {
        const top = ui.div(c).column().wFull().p(14).gap(10);
        defer top.end();
        const bar = ui.div(c).row().wFull().itemsCenter();
        ui.text(c, "New message", .{ .size = sys.scaleFont(15), .weight = .semibold });
        ui.spacer(c);
        const closed = design.iconButton(c, "nm-close", .close, false, sys, "Close (Escape)");
        bar.end();
        if (closed or beside) self.close(c);
        submitted = ui.textField(c, &self.query, .{ .placeholder = "Name or @user:server", .width = .fill, .size = 13 }).submitted;
        if (!env.can_encrypt) ui.text(c, "End-to-end encryption is not available here, so the server can read a new chat.", .{ .size = 11, .color = tk.warning, .wrap = true });
        if (self.failure) |kind| ui.text(c, switch (kind) {
            .forbidden => "The homeserver does not allow this chat.",
            .offline, .network => "Could not start the chat. Check the connection and try again.",
            .rate_limited => "Too many requests. Wait a moment and try again.",
            else => "Could not start the chat. Check the ID and try again.",
        }, .{ .size = 12, .color = tk.@"error", .wrap = true });
    }
    design.hLine(c, tk.outline_variant);
    self.ask(c, env, q);

    var people: std.ArrayList(Person) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const a = c.alloc();
    seen.put(a, env.me, {}) catch return null;
    const exact = validId(q);
    for (env.rooms) |room| for (room.members) |member| {
        if (!matches(member.user_id, member.display_name, q)) continue;
        const entry = seen.getOrPut(a, member.user_id) catch return null;
        if (!entry.found_existing) people.append(a, .{ .user_id = member.user_id, .display_name = member.display_name, .avatar_url = room.avatars.get(member.user_id) }) catch return null;
    };
    std.mem.sort(Person, people.items, {}, struct {
        fn less(_: void, x: Person, y: Person) bool {
            return switch (std.ascii.orderIgnoreCase(x.display_name orelse x.user_id[1..], y.display_name orelse y.user_id[1..])) {
                .eq => std.mem.lessThan(u8, x.user_id, y.user_id),
                else => |order| order == .lt,
            };
        }
    }.less);
    // The frame draws after an answer could replace them.
    if (self.found) |*action| if (q.len > 0) for (action.outcome.?.people) |person| {
        const entry = seen.getOrPut(a, person.user_id) catch return null;
        if (!entry.found_existing) people.append(a, person) catch return null;
    };
    if (exact and !seen.contains(q)) people.insert(a, 0, .{ .user_id = q }) catch return null;

    var chosen: ?Text = null;
    const list = ui.div(c).column().wFull().maxH(@max(120, @min(380, c.size.h - 260))).scrollY().p(6).gap(2);
    defer list.end();
    for (people.items[0..@min(people.items.len, max_shown)]) |person| {
        const picked = row(c, sys, env, person);
        // Enter never writes to someone who only looks like the text.
        const meant = if (exact) std.mem.eql(u8, person.user_id, q) else people.items.len == 1 and q.len > 0;
        if (self.starting == null and (picked or (submitted and meant))) chosen = c.print("{s}", .{person.user_id});
    }
    const status: ?Text = if (self.starting != null)
        "Starting the chat…"
    else if (people.items.len > 0)
        null
    else if (exact)
        "This is your own account."
    else if (q.len == 0)
        "People from your rooms appear here. For anyone else, enter a full ID such as @alice:example.org."
    else if (self.searching != null)
        "Searching…"
    else
        "Nobody found. Enter a full ID such as @alice:example.org.";
    if (status) |text| {
        const box = ui.div(c).wFull().p(10);
        ui.text(c, text, .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
        box.end();
    }
    return chosen;
}

fn matches(user_id: Text, name: ?Text, q: Text) bool {
    if (q.len == 0 or std.ascii.findIgnoreCase(user_id, q) != null) return true;
    return if (name) |known| std.ascii.findIgnoreCase(known, q) != null else false;
}

/// Asks the homeserver once the text rests.
fn ask(self: *NewMessage, c: *ui.Context, env: Env, q: Text) void {
    const now = std.Io.Timestamp.now(env.io, .awake);
    const hash = std.hash.Wyhash.hash(0, q);
    if (hash != self.typed) {
        self.typed = hash;
        self.typed_at = now;
    }
    if (q.len < 2 or hash == self.asked or self.searching != null or env.worker.offline or !env.worker.ready) return;
    const waited = self.typed_at.durationTo(now).toMilliseconds();
    if (waited < rest_ms) return c.frameIn(@as(f32, @floatFromInt(rest_ms - waited)) / 1000);
    self.asked = hash;
    if (self.found) |*old| old.deinit();
    self.found = null;
    self.searching = env.worker.submit(.{ .search_people = q });
}

fn row(c: *ui.Context, sys: design.System, env: Env, person: Person) bool {
    const tk = sys.tokens;
    const label = design.clip(person.display_name orelse person.user_id);
    ui.key(c, c.print("nm:{s}", .{person.user_id}));
    const box = ui.div(c).row().wFull().px(10).py(6).gap(10).itemsCenter().rounded(sys.radius).hover(tk.surface_high).control();
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = true });
    c.addA11y(box.index, .button, c.print("Message {s}", .{label}), "", false, true);
    const picture = ui.div(c).size(32, 32).rounded(sys.radius).bg(tk.surface_high).center();
    if (!env.avatars.picture(c, picture, person.avatar_url, 32, sys.radius)) ui.text(c, @import("../Workspace.zig").initial(label), .{ .size = 12, .weight = .bold });
    picture.end();
    const column = ui.div(c).column().grow().gap(1);
    ui.text(c, label, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
    // Names can be taken by anyone, so the ID is always there.
    if (person.display_name != null) ui.text(c, design.clip(person.user_id), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
    column.end();
    return hit.clicked;
}
