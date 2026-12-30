//! Content of the events that relate to another one (Matrix v1.19).
const std = @import("std");
const matrix = @import("matrix");
const Markdown = @import("Markdown.zig");
const Locations = @import("Locations.zig");
const Polls = @import("Polls.zig");
const Text = []const u8;

/// The event that is replied to.
pub const Target = struct { event_id: Text, sender: Text };

pub const Kind = union(enum) {
    reply: Target,
    edit: Edit,
    /// A custom emoji has its `mxc:` address as the key, and a name for clients that cannot show it.
    reaction: struct { event_id: Text, key: Text, shortcode: ?Text = null },
    thread: Thread,
    poll_start: Polls.Draft,
    poll_edit: Polls.Edit,
    poll_response: Polls.Response,
    poll_end: Polls.End,
    location: Locations.Draft,
    /// Of a live share.
    position: Locations.Position,

    pub const Edit = struct {
        /// The original event, never one of its edits.
        event_id: Text,
        msgtype: Text,
        /// What the original already mentions.
        mentions: []const Text = &.{},
        mentions_room: bool = false,
    };

    pub const Thread = struct {
        root: Text,
        /// Shown as a reply by clients without threads.
        latest: Text,
        /// A genuine reply to a message of the thread.
        reply_to: ?Target = null,
    };

    pub fn eventType(self: Kind) Text {
        return switch (self) {
            .reply, .edit, .thread, .location => "m.room.message",
            .reaction => "m.reaction",
            .poll_start => |draft| Polls.eventType(.start, draft.unstable),
            .poll_edit => |edit| Polls.eventType(.start, edit.draft.unstable),
            .poll_response => |response| Polls.eventType(.response, response.unstable),
            .poll_end => |end| Polls.eventType(.end, end.unstable),
            .position => Locations.position_type,
        };
    }
};

const InReplyTo = struct { event_id: Text };
const Mentions = matrix.send.Mentions;

/// Content JSON of `kind`. `body` is ignored for reactions, polls and places, `formatted` replaces the HTML of its Markdown, `mentions` are users to notify besides those whose IDs are in the body, and `me` is never added to the mentions. Pass an arena.
pub fn content(a: std.mem.Allocator, kind: Kind, body: Text, formatted: ?Text, mentions: []const Text, me: Text) error{OutOfMemory}![]u8 {
    switch (kind) {
        .reaction => |reaction| return stringify(a, .{
            .@"m.relates_to" = .{ .rel_type = "m.annotation", .event_id = reaction.event_id, .key = reaction.key },
            .shortcode = reaction.shortcode,
        }),
        .poll_start => |draft| return Polls.startJson(a, draft),
        .poll_edit => |edit| return Polls.editJson(a, edit),
        .poll_response => |response| return Polls.responseJson(a, response),
        .poll_end => |end| return Polls.endJson(a, end),
        .location => |draft| return Locations.json(a, draft),
        .position => |position| return Locations.positionJson(a, position),
        .reply, .edit, .thread => {},
    }
    var document = try Markdown.parse(a, body);
    document.user_ids = try without(a, &.{ document.user_ids, mentions }, &.{});
    const html = formatted orelse try Markdown.html(a, document, body);
    const format: ?Text = if (html == null) null else "org.matrix.custom.html";
    return switch (kind) {
        .reply => |to| stringify(a, .{
            .msgtype = "m.text",
            .body = body,
            .format = format,
            .formatted_body = html,
            .@"m.mentions" = Mentions{ .user_ids = try without(a, &.{ &.{to.sender}, document.user_ids }, &.{me}), .room = document.room },
            .@"m.relates_to" = .{ .@"m.in_reply_to" = InReplyTo{ .event_id = to.event_id } },
        }),
        .thread => |thread| stringify(a, .{
            .msgtype = "m.text",
            .body = body,
            .format = format,
            .formatted_body = html,
            .@"m.mentions" = Mentions{
                .user_ids = try without(a, &.{ if (thread.reply_to) |to| &.{to.sender} else &.{}, document.user_ids }, &.{me}),
                .room = document.room,
            },
            .@"m.relates_to" = .{
                .rel_type = "m.thread",
                .event_id = thread.root,
                .is_falling_back = thread.reply_to == null,
                .@"m.in_reply_to" = InReplyTo{ .event_id = if (thread.reply_to) |to| to.event_id else thread.latest },
            },
        }),
        .edit => |edit| blk: {
            const added = try without(a, &.{document.user_ids}, try std.mem.concat(a, Text, &.{ edit.mentions, &.{me} }));
            break :blk stringify(a, .{
                .msgtype = edit.msgtype,
                .body = try std.mem.concat(a, u8, &.{ "* ", body }),
                // Only new mentions notify again.
                .@"m.mentions" = Mentions{ .user_ids = added, .room = document.room and !edit.mentions_room },
                .@"m.new_content" = .{
                    .msgtype = edit.msgtype,
                    .body = body,
                    .format = format,
                    .formatted_body = html,
                    .@"m.mentions" = Mentions{
                        .user_ids = try std.mem.concat(a, Text, &.{ edit.mentions, added }),
                        .room = document.room or edit.mentions_room,
                    },
                },
                .@"m.relates_to" = .{ .rel_type = "m.replace", .event_id = edit.event_id },
            });
        },
        .reaction, .poll_start, .poll_edit, .poll_response, .poll_end, .location, .position => unreachable,
    };
}

/// The users of all lists, each once, except `excluded`.
pub fn without(a: std.mem.Allocator, lists: []const []const Text, excluded: []const Text) error{OutOfMemory}![]const Text {
    var users: std.ArrayList(Text) = .empty;
    for (lists) |list| for (list) |user| {
        if (!contains(excluded, user) and !contains(users.items, user)) try users.append(a, user);
    };
    return users.items;
}

fn contains(users: []const Text, user: Text) bool {
    for (users) |other| if (std.mem.eql(u8, other, user)) return true;
    return false;
}

fn stringify(a: std.mem.Allocator, value: anytype) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    content: std.json.Value,
    relation: matrix.relations.Relation,

    fn init(kind: Kind, body: Text) !Decoded {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const json = try content(a, kind, body, null, &.{}, "@me:x");
        const event = try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"content\":{s}}}", .{ kind.eventType(), json });
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, event, .{});
        return .{ .arena = arena, .content = value.object.get("content").?, .relation = matrix.relations.decode(value) };
    }

    fn expectJson(self: *Decoded, expected: Text) !void {
        const actual = try stringify(self.arena.allocator(), self.content);
        try std.testing.expectEqualStrings(expected, actual);
    }
};

test "a reply relates to its target and mentions only another sender, without a quote" {
    var other = try Decoded.init(.{ .reply = .{ .event_id = "$a", .sender = "@bob:x" } }, "yes \"quoted\"\n");
    defer other.arena.deinit();
    try std.testing.expectEqualStrings("$a", other.relation.reply);
    try other.expectJson("{\"msgtype\":\"m.text\",\"body\":\"yes \\\"quoted\\\"\\n\",\"m.mentions\":{\"user_ids\":[\"@bob:x\"]},\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$a\"}}}");

    var own = try Decoded.init(.{ .reply = .{ .event_id = "$a", .sender = "@me:x" } }, "b");
    defer own.arena.deinit();
    try own.expectJson("{\"msgtype\":\"m.text\",\"body\":\"b\",\"m.mentions\":{},\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$a\"}}}");
}

test "an edit replaces the original with new content of the same type and keeps its mentions there" {
    var edit = try Decoded.init(.{ .edit = .{ .event_id = "$o", .msgtype = "m.emote", .mentions = &.{"@bob:x"} } }, "new");
    defer edit.arena.deinit();
    try std.testing.expectEqualStrings("$o", edit.relation.edit.target);
    try std.testing.expect(edit.relation.edit.new_content.object.get("m.relates_to") == null);
    try edit.expectJson("{\"msgtype\":\"m.emote\",\"body\":\"* new\",\"m.mentions\":{},\"m.new_content\":{\"msgtype\":\"m.emote\",\"body\":\"new\",\"m.mentions\":{\"user_ids\":[\"@bob:x\"]}},\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$o\"}}");
}

test "a reaction annotates its target" {
    var reaction = try Decoded.init(.{ .reaction = .{ .event_id = "$a", .key = "👍" } }, "");
    defer reaction.arena.deinit();
    try std.testing.expectEqualStrings("$a", reaction.relation.reaction.target);
    try std.testing.expectEqualStrings("👍", reaction.relation.reaction.key);
}

test "a thread message falls back to the latest event unless it replies to one" {
    var plain = try Decoded.init(.{ .thread = .{ .root = "$r", .latest = "$l" } }, "b");
    defer plain.arena.deinit();
    try std.testing.expectEqualStrings("$r", plain.relation.thread.root);
    try std.testing.expectEqual(null, plain.relation.thread.reply_to);
    try plain.expectJson("{\"msgtype\":\"m.text\",\"body\":\"b\",\"m.mentions\":{},\"m.relates_to\":{\"rel_type\":\"m.thread\",\"event_id\":\"$r\",\"is_falling_back\":true,\"m.in_reply_to\":{\"event_id\":\"$l\"}}}");

    var reply = try Decoded.init(.{ .thread = .{ .root = "$r", .latest = "$l", .reply_to = .{ .event_id = "$t", .sender = "@bob:x" } } }, "b");
    defer reply.arena.deinit();
    try std.testing.expectEqualStrings("$t", reply.relation.thread.reply_to.?);
    try reply.expectJson("{\"msgtype\":\"m.text\",\"body\":\"b\",\"m.mentions\":{\"user_ids\":[\"@bob:x\"]},\"m.relates_to\":{\"rel_type\":\"m.thread\",\"event_id\":\"$r\",\"is_falling_back\":false,\"m.in_reply_to\":{\"event_id\":\"$t\"}}}");
}

test "formatting and mentions in the text are sent, and an edit notifies only new users" {
    const text = "**hi** @eve:x @bob:x @me:x @room";
    const linked = "<a href=\\\"https://matrix.to/#/@eve:x\\\">@eve:x</a> <a href=\\\"https://matrix.to/#/@bob:x\\\">@bob:x</a> <a href=\\\"https://matrix.to/#/@me:x\\\">@me:x</a>";
    const formatted = "\"body\":\"" ++ text ++ "\",\"format\":\"org.matrix.custom.html\",\"formatted_body\":\"<p><strong>hi</strong> " ++ linked ++ " @room</p>\",";
    var reply = try Decoded.init(.{ .reply = .{ .event_id = "$a", .sender = "@bob:x" } }, text);
    defer reply.arena.deinit();
    try reply.expectJson("{\"msgtype\":\"m.text\"," ++ formatted ++ "\"m.mentions\":{\"user_ids\":[\"@bob:x\",\"@eve:x\"],\"room\":true},\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$a\"}}}");

    var thread = try Decoded.init(.{ .thread = .{ .root = "$r", .latest = "$l" } }, text);
    defer thread.arena.deinit();
    try thread.expectJson("{\"msgtype\":\"m.text\"," ++ formatted ++ "\"m.mentions\":{\"user_ids\":[\"@eve:x\",\"@bob:x\"],\"room\":true},\"m.relates_to\":{\"rel_type\":\"m.thread\",\"event_id\":\"$r\",\"is_falling_back\":true,\"m.in_reply_to\":{\"event_id\":\"$l\"}}}");

    var edit = try Decoded.init(.{ .edit = .{ .event_id = "$o", .msgtype = "m.text", .mentions = &.{"@bob:x"}, .mentions_room = true } }, text);
    defer edit.arena.deinit();
    try edit.expectJson("{\"msgtype\":\"m.text\",\"body\":\"* " ++ text ++ "\",\"m.mentions\":{\"user_ids\":[\"@eve:x\"]},\"m.new_content\":{\"msgtype\":\"m.text\"," ++ formatted ++ "\"m.mentions\":{\"user_ids\":[\"@bob:x\",\"@eve:x\"],\"room\":true}},\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$o\"}}");
}
