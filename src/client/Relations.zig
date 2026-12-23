//! Content of the events that relate to another one (Matrix v1.19).
const std = @import("std");
const matrix = @import("matrix");
const Text = []const u8;

/// The event that is replied to.
pub const Target = struct { event_id: Text, sender: Text };

pub const Kind = union(enum) {
    reply: Target,
    edit: Edit,
    reaction: struct { event_id: Text, key: Text },
    thread: Thread,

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
        return if (self == .reaction) "m.reaction" else "m.room.message";
    }
};

const InReplyTo = struct { event_id: Text };
const Mentions = struct { user_ids: ?[]const Text = null, room: ?bool = null };

/// Content JSON of `kind`. `body` is ignored for a reaction, and `me` is never mentioned.
pub fn content(a: std.mem.Allocator, kind: Kind, body: Text, me: Text) error{OutOfMemory}![]u8 {
    var one: [1]Text = undefined;
    return switch (kind) {
        .reply => |to| stringify(a, .{
            .msgtype = "m.text",
            .body = body,
            .@"m.mentions" = mention(&one, to.sender, me),
            .@"m.relates_to" = .{ .@"m.in_reply_to" = InReplyTo{ .event_id = to.event_id } },
        }),
        .thread => |thread| stringify(a, .{
            .msgtype = "m.text",
            .body = body,
            .@"m.mentions" = if (thread.reply_to) |to| mention(&one, to.sender, me) else Mentions{},
            .@"m.relates_to" = .{
                .rel_type = "m.thread",
                .event_id = thread.root,
                .is_falling_back = thread.reply_to == null,
                .@"m.in_reply_to" = InReplyTo{ .event_id = if (thread.reply_to) |to| to.event_id else thread.latest },
            },
        }),
        .edit => |edit| blk: {
            const fallback = try std.mem.concat(a, u8, &.{ "* ", body });
            defer a.free(fallback);
            break :blk stringify(a, .{
                .msgtype = edit.msgtype,
                .body = fallback,
                // Only new mentions notify again, and an edit here adds none.
                .@"m.mentions" = Mentions{},
                .@"m.new_content" = .{
                    .msgtype = edit.msgtype,
                    .body = body,
                    .@"m.mentions" = Mentions{
                        .user_ids = if (edit.mentions.len > 0) edit.mentions else null,
                        .room = if (edit.mentions_room) true else null,
                    },
                },
                .@"m.relates_to" = .{ .rel_type = "m.replace", .event_id = edit.event_id },
            });
        },
        .reaction => |reaction| stringify(a, .{
            .@"m.relates_to" = .{ .rel_type = "m.annotation", .event_id = reaction.event_id, .key = reaction.key },
        }),
    };
}

fn mention(one: *[1]Text, user: Text, me: Text) Mentions {
    if (std.mem.eql(u8, user, me)) return .{};
    one[0] = user;
    return .{ .user_ids = one };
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
        const json = try content(a, kind, body, "@me:x");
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
