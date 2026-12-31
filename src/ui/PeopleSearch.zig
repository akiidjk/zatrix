//! Finds people by name or ID: first who the user has a chat with, then who is in a shared room, then
//! who the homeserver knows. The dialogs to write to someone and to invite someone have one each.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const PeopleSearch = @This();
pub const Person = @import("../client/Direct.zig").Person;
const Text = []const u8;

const max_shown = 50;
/// How long a text rests before the homeserver is asked about it.
const rest_ms = 350;

query: ui.TextBuffer = .{},
/// Hash of the text in the last frame, and when it changed.
typed: u64 = 0,
typed_at: std.Io.Timestamp = .zero,
/// Hash of the text that `found` or `searching` is about.
asked: u64 = 0,
searching: ?u64 = null,
/// Owns the people it brought.
found: ?Inbox.Action = null,

pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    avatars: *Avatars,
    me: Text,
    rooms: []const Inbox.Room,
};

/// What a text found, for this frame.
pub const Result = struct {
    /// Without the user. Each has a name that tells them from the others.
    people: []const Person = &.{},
    /// The text is a whole ID.
    is_exact: bool,

    /// Enter never picks someone who only looks like the text.
    pub fn isMeant(self: Result, person: Person, q: Text) bool {
        return if (self.is_exact) std.mem.eql(u8, person.user_id, q) else self.people.len == 1 and q.len > 0;
    }
};

pub fn deinit(self: *PeopleSearch) void {
    self.drop();
    self.query.deinit();
    self.* = .{};
}

fn drop(self: *PeopleSearch) void {
    if (self.found) |*action| action.deinit();
    self.found = null;
    self.searching = null;
    self.asked = 0;
}

pub fn open(self: *PeopleSearch, text: Text) void {
    self.drop();
    self.query.set(text);
    self.query.focus();
}

pub fn close(self: *PeopleSearch) void {
    self.drop();
    self.query.set("");
}

/// Takes the answer to a search of this. False for any other action, which the caller keeps.
pub fn complete(self: *PeopleSearch, action: *Inbox.Action) bool {
    if (action.request != .search_people or self.searching != action.id) return false;
    self.searching = null;
    if (action.outcome.? != .people) {
        action.deinit();
        return true;
    }
    if (self.found) |*old| old.deinit();
    self.found = action.*;
    return true;
}

pub fn validId(text: Text) bool {
    const id = matrix.UserId.parseHistorical(text) catch return false;
    return id.localpart.len > 0;
}

/// Asks the homeserver too, once the text rests.
pub fn look(self: *PeopleSearch, c: *ui.Context, env: Env, q: Text) std.mem.Allocator.Error!Result {
    self.ask(c, env, q);
    const a = c.alloc();
    var people: std.ArrayList(Person) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.put(a, env.me, {});
    const is_exact = validId(q);
    for ([_]bool{ true, false }) |only_chats| {
        const first = people.items.len;
        for (env.rooms) |room| for (room.members) |member| {
            if (only_chats and !std.mem.eql(u8, room.direct_user orelse "", member.user_id)) continue;
            if (!matches(member.user_id, member.display_name, q)) continue;
            const entry = try seen.getOrPut(a, member.user_id);
            if (!entry.found_existing) try people.append(a, .{ .user_id = member.user_id, .display_name = member.display_name, .avatar_url = room.avatars.get(member.user_id) });
        };
        std.mem.sort(Person, people.items[first..], {}, struct {
            fn less(_: void, x: Person, y: Person) bool {
                return switch (std.ascii.orderIgnoreCase(x.display_name orelse x.user_id[1..], y.display_name orelse y.user_id[1..])) {
                    .eq => std.mem.lessThan(u8, x.user_id, y.user_id),
                    else => |order| order == .lt,
                };
            }
        }.less);
    }
    // The frame draws after an answer could replace them.
    if (self.found) |*action| if (q.len > 0) for (action.outcome.?.people) |person| {
        const entry = try seen.getOrPut(a, person.user_id);
        if (!entry.found_existing) try people.append(a, person);
    };
    if (is_exact and !seen.contains(q)) try people.insert(a, 0, .{ .user_id = q });
    const shown = people.items[0..@min(people.items.len, max_shown)];
    const members = try a.alloc(Inbox.RoomMember, shown.len);
    for (members, shown) |*member, person| member.* = .{ .user_id = person.user_id, .display_name = person.display_name };
    for (shown) |*person| person.display_name = design.personName(c, members, person.user_id);
    return .{ .people = shown, .is_exact = is_exact };
}

fn matches(user_id: Text, name: ?Text, q: Text) bool {
    if (q.len == 0 or std.ascii.findIgnoreCase(user_id, q) != null) return true;
    return if (name) |known| std.ascii.findIgnoreCase(known, q) != null else false;
}

fn ask(self: *PeopleSearch, c: *ui.Context, env: Env, q: Text) void {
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

/// Why nobody is there. Null while there is someone.
pub fn emptyText(self: *const PeopleSearch, sys: design.System, result: Result, q: Text) ?Text {
    if (result.people.len > 0) return null;
    if (result.is_exact) return sys.t("This is your own account.");
    if (q.len == 0) return sys.t("People from your rooms appear here. For anyone else, enter a full ID such as @alice:example.org.");
    return if (self.searching != null) sys.t("Searching…") else sys.t("Nobody found. Enter a full ID such as @alice:example.org.");
}

/// The picture and name of a person, in the open row of whoever lists them.
pub fn viewPerson(c: *ui.Context, sys: design.System, avatars: *Avatars, person: Person) void {
    const tk = sys.tokens;
    const label = design.clip(person.display_name orelse design.localpart(person.user_id));
    const picture = ui.div(c).size(32, 32).rounded(sys.radius).bg(tk.surface_high).center();
    if (!avatars.picture(c, picture, person.avatar_url, 32, sys.radius)) ui.text(c, @import("../Workspace.zig").initial(label), .{ .size = 12, .weight = .bold });
    picture.end();
    // Names can be taken by anyone, so the pointer finds the ID.
    const column = ui.div(c).column().grow().minW(0).gap(1).tooltip(design.clip(person.user_id), .{});
    ui.text(c, label, .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
    column.end();
}
