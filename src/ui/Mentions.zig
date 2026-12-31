//! Suggests whom to mention while the user types `@` and a part of a name: members of the room, everyone
//! in it and its roles. Matrix knows no roles, so a role goes out as its name in the text and as the IDs of
//! who has it in `m.mentions`.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("../Inbox.zig");
const Markdown = @import("../client/Markdown.zig");
const Moderation = @import("../client/Moderation.zig");
const design = @import("../design.zig");
const MessageText = @import("MessageText.zig");
const Text = []const u8;
const Mentions = @This();

const max_shown = 8;
/// Of these, for `@room` and roles.
const max_groups = 3;
const row_h = 32;

/// More members are not notified through roles. An event has little room for IDs, and `@room` is for all.
pub const max_called = 50;

pub const Role = struct { name: Text, color: ?u24 = null, icon: ?Moderation.RoleIcon = null, user_ids: []const Text = &.{} };

/// Role styling for a message author in the timeline or a thread.
pub const AuthorStyle = struct {
    color: ?u24 = null,
    icon: ?Moderation.RoleIcon = null,
};

/// Whom a text of the open room can mention.
pub const People = struct {
    members: []const Inbox.RoomMember = &.{},
    me: Text = "",
    roles: []const Role = &.{},
    /// Moderation state of the open room, for sender role colors and icons.
    moderation: ?*const Moderation.State = null,
    /// Whether the power levels let the user notify the whole room, which goes for roles too.
    may_notify: bool = false,
    /// Takes the Matrix ID of a mention that was clicked, allocated with `std.heap.c_allocator`.
    opened: ?*?[]u8 = null,

    pub fn of(a: std.mem.Allocator, members: []const Inbox.RoomMember, me: Text, state: ?*const Moderation.State, opened: *?[]u8) People {
        var result: People = .{ .members = members, .me = me, .moderation = state, .opened = opened };
        const found = state orelse return result;
        if (found.levels) |levels| result.may_notify = levels.own >= levels.values[@backingInt(Moderation.Threshold.notify_room)];
        var roles: std.ArrayList(Role) = .empty;
        for (found.roles) |role| {
            // Not translated, as others have to find the same name in the text.
            const name = role.name orelse switch (role.level) {
                100 => "Admin",
                50 => "Moderator",
                else => continue,
            };
            if (role.user_ids.len > 0 and Markdown.canNameRole(name)) roles.append(a, .{ .name = name, .color = role.color, .icon = role.icon, .user_ids = role.user_ids }) catch return result;
        }
        result.roles = roles.items;
        return result;
    }

    /// Role color and icon for a user in the open room, if their role defines either.
    pub fn styleOf(self: People, user_id: Text) AuthorStyle {
        const found = self.moderation orelse return .{};
        const level: i64 = if (found.power(user_id)) |power|
            power.level orelse return .{ .icon = .crown }
        else if (found.levels) |levels|
            levels.values[@backingInt(Moderation.Threshold.users_default)]
        else
            return .{};
        const role = found.role(level) orelse return .{};
        return .{ .color = role.color, .icon = role.icon };
    }

    pub fn withRoles(self: People, a: std.mem.Allocator, blocks: []const Markdown.Block) error{OutOfMemory}![]const Markdown.Block {
        const names = try a.alloc(Text, self.roles.len);
        for (names, self.roles) |*name, role| name.* = role.name;
        return Markdown.nameRoles(a, blocks, names);
    }
};

/// Whom the roles in a text stand for.
pub const Called = struct {
    has_roles: bool = false,
    /// Members of the roles, without the user.
    count: usize = 0,
    /// Those to notify. None if the user may not, or if they are too many.
    user_ids: []const Text = &.{},
};

/// `before` is the text that an edit changes. Its roles were notified already. Pass an arena.
pub fn called(a: std.mem.Allocator, people: People, text: Text, before: Text) error{OutOfMemory}!Called {
    if (people.roles.len == 0 or text.len > Markdown.max_shown or std.mem.findScalar(u8, text, '@') == null) return .{};
    const old = try a.alloc(bool, people.roles.len);
    @memset(old, false);
    const new = try a.dupe(bool, old);
    for ([_]Text{ before, text }, [_][]bool{ old, new }) |body, marks| {
        for (try people.withRoles(a, (try Markdown.parse(a, body)).blocks)) |block| {
            if (block.kind == .quote) continue;
            for (block.runs) |run| if (run.object == .role) {
                marks[run.object.role] = true;
            };
        }
    }
    var result: Called = .{};
    var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (people.roles, old, new) |role, was, is| {
        if (was or !is) continue;
        result.has_roles = true;
        for (role.user_ids) |id| if (!std.mem.eql(u8, id, people.me)) try ids.put(a, id, {});
    }
    result.count = ids.count();
    if (people.may_notify and result.count <= max_called) result.user_ids = ids.keys();
    return result;
}

/// Says over a composer whom its text mentions and what its roles will do, as a text field has one look
/// for all of its text.
pub fn note(c: *ui.Context, sys: design.System, text: Text, before: Text) void {
    namesNote(c, sys, text) catch {};
    const found = called(c.alloc(), sys.people, text, before) catch return;
    if (!found.has_roles) return;
    const words = if (!sys.people.may_notify)
        sys.t("You may not notify roles in this room, so they are only text.")
    else if (found.count > max_called)
        sys.fmt(c, "The roles in your message have {d} members. Zatrix notifies at most {d}, so nobody is.", .{ found.count, max_called })
    else
        sys.count(c, found.count, "Notifies 1 person through a role", "Notifies {d} people through a role");
    ui.key(c, "role-note");
    ui.text(c, words, .{ .size = sys.size(.caption), .color = if (found.user_ids.len > 0) sys.tokens.on_surface_variant else sys.tokens.warning, .wrap = true });
}

fn namesNote(c: *ui.Context, sys: design.System, text: Text) error{OutOfMemory}!void {
    if (text.len > Markdown.max_shown or std.mem.findScalar(u8, text, '@') == null) return;
    var found: std.ArrayList(u8) = .empty;
    for ((try Markdown.parse(c.alloc(), text)).user_ids) |id| for (sys.people.members) |member| {
        if (std.mem.eql(u8, member.user_id, id)) try found.print(c.alloc(), "{s} ", .{id});
    };
    if (found.items.len == 0) return;
    ui.key(c, "mention-note");
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer row.end();
    ui.text(c, sys.t("Mentions"), .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant });
    const names = ui.div(c).row().w(0).grow().minW(0).clip();
    MessageText.plainText(c, sys, found.items, .{ .size = sys.size(.caption), .truncate = .ellipsis });
    names.end();
}

/// What the list offers.
const Offer = union(enum) {
    member: Inbox.RoomMember,
    everyone,
    role: Role,

    /// With the `@`.
    fn text(self: Offer, c: *ui.Context) Text {
        return switch (self) {
            .member => |member| member.user_id,
            .everyone => "@room",
            .role => |role| c.print("@{s}", .{role.name}),
        };
    }
};

index: usize = 0,
/// The part that `index` belongs to, by its hash.
part: u64 = 0,
/// The part whose suggestions Escape closed.
dismissed: u64 = 0,
open: bool = false,

pub fn escape(self: *Mentions) bool {
    if (!self.open) return false;
    self.open = false;
    self.dismissed = self.part;
    return true;
}

/// Shows the suggestions above the field, and takes the keys that choose one from it. Call right
/// before drawing the field.
pub fn view(self: *Mentions, c: *ui.Context, sys: design.System, field: *ui.TextBuffer) void {
    const people = sys.people;
    if (field.last_id == 0 or c.focus != field.last_id) return;
    const edit = c.edits.get(field.last_id) orelse return;
    const text = field.text();
    const caret = field.want_caret orelse edit.caret;
    if (edit.marked != null or caret > text.len or (edit.anchor != edit.caret and field.want_caret == null)) return;
    const at = start(text[0..caret]) orelse {
        self.dismissed = 0;
        return;
    };
    const query = text[at + 1 .. caret];
    var hash: std.hash.Wyhash = .init(field.last_id);
    hash.update(std.mem.asBytes(&at));
    hash.update(query);
    const part = hash.final();
    if (part != self.part) self.index = 0;
    self.part = part;
    if (part == self.dismissed) return;

    var groups: [max_groups]Offer = undefined;
    const group_count = if (people.may_notify) matchGroups(people.roles, query, &groups) else 0;
    var members: [max_shown]Inbox.RoomMember = undefined;
    const member_count = match(people.members, people.me, query, members[0 .. max_shown - group_count]);
    var found: [max_shown]Offer = undefined;
    for (members[0..member_count], found[0..member_count]) |member, *offer| offer.* = .{ .member = member };
    const count = member_count + group_count;
    @memcpy(found[member_count..count], groups[0..group_count]);
    if (count == 0) return;
    self.open = true;
    self.index = @min(self.index, count - 1);
    var chosen: ?usize = null;
    if (design.takeListKey(c, true)) |key| switch (key) {
        .up => self.index = if (self.index == 0) count - 1 else self.index - 1,
        .down => self.index = (self.index + 1) % count,
        .choose => chosen = self.index,
    };

    if (c.rects.get(field.last_id)) |box| {
        const h: f32 = @as(f32, @floatFromInt(count)) * row_h + 10;
        ui.key(c, "mentions");
        const list = ui.div(c).fixed().offset(box.x, @max(0, box.y - h - 8)).w(@min(320, box.w)).h(h).layer(6).column().p(4)
            .rounded(sys.radius_md).bg(sys.tokens.surface_low).border(sys.tokens.outline_variant).borderW(1).occlude();
        defer list.end();
        for (found[0..count], 0..) |offer, i| {
            const text_of = offer.text(c);
            ui.key(c, text_of);
            const row = ui.div(c).row().wFull().h(row_h).px(8).gap(8).itemsCenter().rounded(sys.radius)
                .bg(if (i == self.index) sys.tokens.primary_container else sys.tokens.surface_low).hover(sys.tokens.primary_container).control();
            const name: Text, const hint: Text = switch (offer) {
                .member => |member| .{ design.personName(c, people.members, member.user_id), "" },
                .everyone => .{ text_of, sys.t("Everyone in this room") },
                .role => |role| .{ text_of, sys.count(c, role.user_ids.len, "Role of 1 member", "Role of {d} members") },
            };
            if (offer == .role) if (offer.role.icon) |kind| {
                design.icon(c, @import("Moderation.zig").roleIconKind(kind), 13, if (offer.role.color != null) sys.roleColor(offer.role.color) else sys.tokens.on_surface_variant);
            };
            if (offer == .member) @import("Avatars.zig").mark(c, sys, offer.member.user_id, name, 20);
            ui.text(c, if (offer == .role) design.clipTo(name, Moderation.max_role_name + 1) else name, .{ .size = sys.size(.body), .weight = .medium, .color = if (offer == .role) sys.roleColor(offer.role.color) else null, .truncate = .ellipsis });
            if (hint.len > 0) ui.text(c, hint, .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
            row.end();
            // The press, as it also takes the focus from the field.
            if (row.hovered() and c.input.pressed and c.input.button == .left) chosen = i;
        }
    }
    if (chosen) |i| {
        const inserted = c.print("{s} ", .{found[i].text(c)});
        // With the rest of the word, if the caret is inside it.
        if (field.replace(at, wordEnd(text, caret), inserted) == inserted.len) field.want_caret = at + inserted.len;
        field.focus();
        self.open = false;
        c.changed = true;
    }
}

/// Where the `@` is that the end of the text belongs to.
fn start(text: Text) ?usize {
    const at = std.mem.findScalarLast(u8, text, '@') orelse return null;
    if (at > 0 and std.mem.findScalar(u8, " \t\n(", text[at - 1]) == null) return null;
    // A whole Matrix ID needs no more help.
    return if (std.mem.findAny(u8, text[at..], " \t\n:") == null) at else null;
}

/// Where the name or the Matrix ID around the caret ends, without the punctuation of the sentence.
fn wordEnd(text: Text, caret: usize) usize {
    var end = caret;
    while (end < text.len) : (end += 1) {
        if (inWord(text[end])) continue;
        const joins = std.mem.findScalar(u8, ".-=/+:", text[end]) != null;
        if (!joins or end + 1 == text.len or !inWord(text[end + 1])) break;
    }
    return end;
}

fn inWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
}

/// Names that start with the query come first.
fn match(members: []const Inbox.RoomMember, me: Text, query: Text, out: []Inbox.RoomMember) usize {
    var count: usize = 0;
    for ([_]bool{ true, false }) |first| for (members) |member| {
        if (count == out.len) return count;
        if (std.mem.eql(u8, member.user_id, me)) continue;
        const local = std.mem.sliceTo(member.user_id[@min(1, member.user_id.len)..], ':');
        const name = member.display_name orelse local;
        const starts = std.ascii.startsWithIgnoreCase(name, query) or std.ascii.startsWithIgnoreCase(local, query);
        if (starts != first) continue;
        if (!starts and std.ascii.findIgnoreCase(name, query) == null and std.ascii.findIgnoreCase(local, query) == null) continue;
        out[count] = member;
        count += 1;
    };
    return count;
}

/// Of `@room` and the roles those that start with the query, and then roles with it inside.
fn matchGroups(roles: []const Role, query: Text, out: *[max_groups]Offer) usize {
    var count: usize = 0;
    if (std.ascii.startsWithIgnoreCase("room", query)) {
        out[0] = .everyone;
        count = 1;
    }
    for ([_]bool{ true, false }) |first| for (roles) |role| {
        if (count == out.len) return count;
        const at = std.ascii.findIgnoreCase(role.name, query) orelse continue;
        if ((at == 0) != first) continue;
        out[count] = .{ .role = role };
        count += 1;
    };
    return count;
}

test "a role calls its members once, without the user, not in a quote, and no more than fit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var many: [max_called + 1]Text = undefined;
    for (&many, 0..) |*id, i| id.* = try std.fmt.allocPrint(a, "@u{d}:x", .{i});
    var people: People = .{ .me = "@me:x", .may_notify = true, .roles = &.{
        .{ .name = "Helper", .user_ids = &.{ "@bob:x", "@me:x", "@eve:x" } },
        .{ .name = "Night shift", .user_ids = &.{ "@eve:x", "@kim:x" } },
        .{ .name = "Crowd", .user_ids = &many },
    } };
    const both = try called(a, people, "@helper and @Night shift", "");
    try std.testing.expectEqual(3, both.user_ids.len);
    try std.testing.expectEqualStrings("@bob:x", both.user_ids[0]);
    // An edit calls only the role that is new.
    const edited = try called(a, people, "@helper and @Night shift", "hey @Helper");
    try std.testing.expectEqual(2, edited.user_ids.len);
    try std.testing.expect(!(try called(a, people, "> @Helper", "")).has_roles and !(try called(a, people, "`@Helper`", "")).has_roles);
    const crowd = try called(a, people, "@Crowd", "");
    try std.testing.expect(crowd.count == max_called + 1 and crowd.user_ids.len == 0);
    people.may_notify = false;
    const refused = try called(a, people, "@Helper", "");
    try std.testing.expect(refused.has_roles and refused.user_ids.len == 0);
}

test "an @ asks for members only at the start of a word, and good matches come first" {
    try std.testing.expectEqual(0, start("@").?);
    try std.testing.expectEqual(3, start("hi @bo").?);
    for ([_]Text{ "", "bob", "mail@bo", "@bob hi", "@bob:matrix.test" }) |none| try std.testing.expect(start(none) == null);
    try std.testing.expectEqual(16, wordEnd("@bob:matrix.test hi", 3));
    try std.testing.expectEqual(4, wordEnd("@bob: hi", 3));
    try std.testing.expectEqual(4, wordEnd("@bob.", 4));
    const members = [_]Inbox.RoomMember{
        .{ .user_id = "@jacob:a.test" },
        .{ .user_id = "@x:a.test", .display_name = "Bob" },
        .{ .user_id = "@bob:a.test", .display_name = "Robert" },
        .{ .user_id = "@me:a.test", .display_name = "Bobby" },
        .{ .user_id = "@eve:a.test" },
    };
    var out: [max_shown]Inbox.RoomMember = undefined;
    try std.testing.expectEqual(3, match(&members, "@me:a.test", "b", &out));
    try std.testing.expectEqualStrings("@x:a.test", out[0].user_id);
    try std.testing.expectEqualStrings("@bob:a.test", out[1].user_id);
    try std.testing.expectEqualStrings("@jacob:a.test", out[2].user_id);
}
