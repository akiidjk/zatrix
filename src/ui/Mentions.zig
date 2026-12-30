//! Suggests the members of the room while the user types `@` and a part of their name.
const std = @import("std");
const ui = @import("nanoui").ui;
const Inbox = @import("../Inbox.zig");
const design = @import("../design.zig");
const Text = []const u8;
const Mentions = @This();

const max_shown = 6;
const row_h = 32;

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
pub fn view(self: *Mentions, c: *ui.Context, sys: design.System, members: []const Inbox.RoomMember, me: Text, field: *ui.TextBuffer) void {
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

    var found: [max_shown]Inbox.RoomMember = undefined;
    const count = match(members, me, query, &found);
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
            .rounded(design.radii.md).bg(sys.tokens.surface_low).border(sys.tokens.outline_variant).borderW(1).occlude();
        defer list.end();
        for (found[0..count], 0..) |member, i| {
            ui.key(c, member.user_id);
            const row = ui.div(c).row().wFull().h(row_h).px(8).gap(8).itemsCenter().rounded(sys.radius)
                .bg(if (i == self.index) sys.tokens.primary_container else sys.tokens.surface_low).hover(sys.tokens.primary_container).control();
            if (member.display_name) |name| ui.text(c, design.clip(name), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
            ui.text(c, design.clip(member.user_id), .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
            row.end();
            // The press, as it also takes the focus from the field.
            if (row.hovered() and c.input.pressed and c.input.button == .left) chosen = i;
        }
    }
    if (chosen) |i| {
        const id = found[i].user_id;
        const inserted = c.print("{s} ", .{id});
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
fn match(members: []const Inbox.RoomMember, me: Text, query: Text, out: *[max_shown]Inbox.RoomMember) usize {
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
