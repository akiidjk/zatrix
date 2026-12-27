//! Polls (MSC3381): the content of their events, and what the events of a room add up to. Sends the
//! stable format, and answers a poll in the format that it came in, as other clients read only one.
const std = @import("std");
const Inbox = @import("../Inbox.zig");
const Text = []const u8;
const Value = std.json.Value;
const string = Inbox.string;
const field = Inbox.field;

pub const max_answers = 20;
const unstable_prefix = "org.matrix.msc3381.poll.";

pub const Answer = struct { id: Text, text: Text, votes: usize = 0, mine: bool = false };

pub const Poll = struct {
    question: Text,
    /// At least one and at most `max_answers`, each with another ID.
    answers: []const Answer,
    /// The votes show while it is open.
    disclosed: bool,
    max_selections: usize = 1,
    ended: bool = false,
    /// Users with a valid vote.
    voters: usize = 0,
    unstable: bool = false,

    pub fn showsVotes(self: Poll) bool {
        return self.disclosed or self.ended;
    }

    pub fn hasVoted(self: Poll) bool {
        for (self.answers) |answer| if (answer.mine) return true;
        return false;
    }

    /// The share of the voters who chose the answer, from 0 to 100.
    pub fn percent(self: Poll, answer: Answer) usize {
        return if (self.voters == 0) 0 else (answer.votes * 100 + self.voters / 2) / self.voters;
    }

    fn best(self: Poll) usize {
        var most: usize = 0;
        for (self.answers) |answer| most = @max(most, answer.votes);
        return most;
    }

    pub fn leads(self: Poll, answer: Answer) bool {
        return answer.votes > 0 and answer.votes == self.best();
    }

    /// The leading answers in words, like "Tea and Milk (2 votes each)".
    pub fn result(self: Poll, a: std.mem.Allocator) error{OutOfMemory}!Text {
        const most = self.best();
        if (most == 0) return "No votes";
        var out: std.ArrayList(u8) = .empty;
        var left: usize = 0;
        for (self.answers) |answer| left += @intFromBool(self.leads(answer));
        const tied = left > 1;
        for (self.answers) |answer| {
            if (!self.leads(answer)) continue;
            left -= 1;
            try out.appendSlice(a, answer.text);
            if (left > 0) try out.appendSlice(a, if (left == 1) " and " else ", ");
        }
        return std.fmt.allocPrint(a, "{s} ({d} {s}{s})", .{ out.items, most, if (most == 1) "vote" else "votes", if (tied) " each" else "" });
    }
};

/// What the own vote is after a click on an answer. A click on a chosen answer takes it back, so a
/// click on the only one clears the vote. Null if no more answers can be chosen.
pub fn choose(a: std.mem.Allocator, poll: Poll, id: Text) error{OutOfMemory}!?[]const Text {
    var chosen: std.ArrayList(Text) = .empty;
    var had = false;
    for (poll.answers) |answer| {
        if (std.mem.eql(u8, answer.id, id)) had = answer.mine else if (answer.mine and poll.max_selections > 1) try chosen.append(a, answer.id);
    }
    if (had) return chosen.items;
    if (chosen.items.len >= poll.max_selections) return null;
    try chosen.append(a, id);
    return chosen.items;
}

/// The poll as if the own vote were `selections`.
pub fn withVote(a: std.mem.Allocator, poll: Poll, selections: []const Text) error{OutOfMemory}!Poll {
    var next = poll;
    const answers = try a.dupe(Answer, poll.answers);
    for (answers) |*answer| {
        const mine = contains(selections, answer.id);
        if (answer.mine and !mine) answer.votes -|= 1;
        if (mine and !answer.mine) answer.votes += 1;
        answer.mine = mine;
    }
    next.answers = answers;
    if (poll.hasVoted()) next.voters -|= 1;
    if (next.hasVoted()) next.voters += 1;
    return next;
}

pub fn isVote(poll: Poll, selections: []const Text) bool {
    for (poll.answers) |answer| if (answer.mine != contains(selections, answer.id)) return false;
    return true;
}

fn contains(ids: []const Text, id: Text) bool {
    for (ids) |other| if (std.mem.eql(u8, other, id)) return true;
    return false;
}

pub const Type = enum { start, response, end };

pub fn typeOf(event_type: Text) ?Type {
    for ([_]Text{ "m.poll.", unstable_prefix }) |prefix| {
        if (std.mem.cutPrefix(u8, event_type, prefix)) |name| return std.meta.stringToEnum(Type, name);
    }
    return null;
}

pub fn eventType(kind: Type, unstable: bool) Text {
    return switch (kind) {
        inline else => |tag| if (unstable) unstable_prefix ++ @tagName(tag) else "m.poll." ++ @tagName(tag),
    };
}

/// The poll that the content of a start event describes, without votes. Null if it is none.
pub fn parse(a: std.mem.Allocator, content: Value) error{OutOfMemory}!?Poll {
    const stable = field(content, "m.poll");
    const block = stable orelse field(content, unstable_prefix ++ "start") orelse return null;
    const question = textOf(field(block, "question") orelse return null) orelse return null;
    const listed = field(block, "answers") orelse return null;
    if (listed != .array) return null;
    var answers: std.ArrayList(Answer) = .empty;
    next: for (listed.array.items) |entry| {
        if (answers.items.len == max_answers) break;
        const id = string(entry, "m.id") orelse string(entry, "id") orelse continue;
        const text = textOf(entry) orelse continue;
        for (answers.items) |known| if (std.mem.eql(u8, known.id, id)) continue :next;
        try answers.append(a, .{ .id = try a.dupe(u8, id), .text = try a.dupe(u8, text) });
    }
    if (answers.items.len == 0) return null;
    const kind = string(block, "kind") orelse "";
    return .{
        .question = try a.dupe(u8, question),
        .answers = answers.items,
        .disclosed = for ([_]Text{ "m.disclosed", "m.poll.disclosed", unstable_prefix ++ "disclosed" }) |name| {
            if (std.mem.eql(u8, kind, name)) break true;
        } else false,
        .max_selections = @min(answers.items.len, @max(1, number(field(block, "max_selections")) orelse 1)),
        .unstable = stable == null,
    };
}

fn number(value: ?Value) ?usize {
    return switch (value orelse return null) {
        .number_string => |digits| std.fmt.parseInt(usize, digits, 10) catch null,
        .integer => |integer| std.math.cast(usize, integer),
        else => null,
    };
}

/// Plain text of extensible content, in the stable or the unstable format.
pub fn textOf(content: Value) ?Text {
    if (field(content, "m.text")) |stable| switch (stable) {
        .string => |text| if (text.len > 0) return text,
        .array => |parts| for (parts.items) |part| {
            if (std.mem.eql(u8, string(part, "mimetype") orelse "text/plain", "text/plain")) return string(part, "body") orelse continue;
        },
        else => {},
    };
    return string(content, "org.matrix.msc1767.text") orelse string(content, "body");
}

/// When an event was sent. Its place in the timeline decides between equal times.
const Moment = struct {
    ts: i64,
    order: usize,

    fn isBefore(self: Moment, other: Moment) bool {
        return if (self.ts != other.ts) self.ts < other.ts else self.order < other.order;
    }
};

const Reply = struct { kind: enum { edit, response, end }, sender: Text, at: Moment, content: Value };

/// The votes, edits and ends of all polls of a room.
pub const Replies = struct {
    by_poll: std.StringHashMapUnmanaged(std.ArrayList(Reply)) = .empty,

    /// `event` is decrypted, and events come in the order of the timeline. Skips what is no reply.
    pub fn add(self: *Replies, a: std.mem.Allocator, event: Value, order: usize) error{OutOfMemory}!void {
        const kind = typeOf(string(event, "type") orelse return) orelse return;
        const content = field(event, "content") orelse return;
        const related = field(content, "m.relates_to") orelse return;
        const is_edit = std.mem.eql(u8, string(related, "rel_type") orelse return, "m.replace");
        if (!is_edit and !std.mem.eql(u8, string(related, "rel_type").?, "m.reference")) return;
        const target = string(related, "event_id") orelse return;
        const stamp = field(event, "origin_server_ts") orelse return;
        if (stamp != .number_string) return;
        const reply: Reply = .{
            .kind = switch (kind) {
                .start => if (is_edit) .edit else return,
                .response => if (is_edit) return else .response,
                .end => if (is_edit) return else .end,
            },
            .sender = string(event, "sender") orelse return,
            .at = .{ .ts = std.fmt.parseInt(i64, stamp.number_string, 10) catch return, .order = order },
            .content = if (is_edit) field(content, "m.new_content") orelse return else content,
        };
        const slot = try self.by_poll.getOrPutValue(a, target, .empty);
        try slot.value_ptr.append(a, reply);
    }

    /// The poll of a start event with all that belongs to it, or null if it is none. `moderators` may
    /// end the polls of others.
    pub fn poll(self: *const Replies, a: std.mem.Allocator, event_id: Text, creator: Text, content: Value, me: Text, moderators: []const Text) error{OutOfMemory}!?struct { poll: Poll, edited: bool } {
        const replies: []const Reply = if (self.by_poll.get(event_id)) |list| list.items else &.{};
        var ended: ?Moment = null;
        for (replies) |reply| {
            if (reply.kind != .end or !(std.mem.eql(u8, reply.sender, creator) or contains(moderators, reply.sender))) continue;
            if (ended == null or reply.at.isBefore(ended.?)) ended = reply.at;
        }
        var shown = try parse(a, content);
        var edit: ?Moment = null;
        for (replies) |reply| {
            if (reply.kind != .edit or !std.mem.eql(u8, reply.sender, creator)) continue;
            if (isAfter(reply.at, ended) or (edit != null and reply.at.isBefore(edit.?))) continue;
            shown = try parse(a, reply.content) orelse continue;
            edit = reply.at;
        }
        var result = shown orelse return null;
        // An edit does not change the format that the poll came in.
        result.unstable = field(content, "m.poll") == null;
        result.ended = ended != null;

        // The latest vote of a user counts, also if it is not valid.
        var votes: std.StringArrayHashMapUnmanaged(Reply) = .empty;
        defer votes.deinit(a);
        for (replies) |reply| {
            if (reply.kind != .response or isAfter(reply.at, ended)) continue;
            const slot = try votes.getOrPut(a, reply.sender);
            if (!slot.found_existing or slot.value_ptr.at.isBefore(reply.at)) slot.value_ptr.* = reply;
        }
        const answers = try a.dupe(Answer, result.answers);
        for (votes.keys(), votes.values()) |user, vote| {
            var chosen: [max_answers]bool = @splat(false);
            if (!select(answers, result.max_selections, vote.content, &chosen)) continue;
            result.voters += 1;
            for (answers, chosen[0..answers.len]) |*answer, is_chosen| if (is_chosen) {
                answer.votes += 1;
                if (std.mem.eql(u8, user, me)) answer.mine = true;
            };
        }
        result.answers = answers;
        return .{ .poll = result, .edited = edit != null };
    }

    fn isAfter(at: Moment, end: ?Moment) bool {
        return if (end) |moment| moment.isBefore(at) else false;
    }

    /// False for a vote that names nothing or an unknown answer, which counts for no answer at all.
    fn select(answers: []const Answer, max: usize, content: Value, chosen: *[max_answers]bool) bool {
        const selections = field(content, "m.selections") orelse
            field(field(content, unstable_prefix ++ "response") orelse return false, "answers") orelse return false;
        if (selections != .array or selections.array.items.len == 0) return false;
        for (selections.array.items[0..@min(max, selections.array.items.len)]) |id| {
            if (id != .string) return false;
            const at = for (answers, 0..) |answer, index| {
                if (std.mem.eql(u8, answer.id, id.string)) break index;
            } else return false;
            chosen[at] = true;
        }
        return true;
    }
};

/// What the content of an event about a poll is made of.
pub const Draft = struct {
    question: Text,
    answers: []const struct { id: Text, text: Text },
    disclosed: bool = true,
    max_selections: usize = 1,
    unstable: bool = false,
};
pub const Edit = struct { event_id: Text, draft: Draft };
pub const Response = struct { event_id: Text, selections: []const Text, unstable: bool = false };
pub const End = struct {
    event_id: Text,
    /// The result in words, for clients without polls.
    summary: Text,
    results: []const struct { id: Text, votes: usize } = &.{},
    unstable: bool = false,
};

/// For clients without polls.
pub fn fallback(a: std.mem.Allocator, draft: Draft) error{OutOfMemory}!Text {
    var out: std.Io.Writer.Allocating = .init(a);
    out.writer.writeAll(draft.question) catch return error.OutOfMemory;
    for (draft.answers, 1..) |answer, index| out.writer.print("\n{d}. {s}", .{ index, answer.text }) catch return error.OutOfMemory;
    return out.written();
}

pub fn startJson(a: std.mem.Allocator, draft: Draft) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    write(&json, a, draft, "", null) catch return error.OutOfMemory;
    return out.written();
}

pub fn editJson(a: std.mem.Allocator, edit: Edit) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    write(&json, a, edit.draft, "* ", edit.event_id) catch return error.OutOfMemory;
    return out.written();
}

fn write(json: *std.json.Stringify, a: std.mem.Allocator, draft: Draft, mark: Text, edits: ?Text) !void {
    try json.beginObject();
    try writeText(json, try std.mem.concat(a, u8, &.{ mark, try fallback(a, draft) }), draft.unstable, true);
    if (edits) |event_id| {
        try json.objectField("m.new_content");
        try write(json, a, draft, "", null);
        try json.objectField("m.relates_to");
        try json.write(.{ .rel_type = "m.replace", .event_id = event_id });
        return json.endObject();
    }
    try json.objectField(if (draft.unstable) unstable_prefix ++ "start" else "m.poll");
    try json.beginObject();
    try json.objectField("kind");
    try json.write(if (draft.unstable)
        (if (draft.disclosed) unstable_prefix ++ "disclosed" else unstable_prefix ++ "undisclosed")
    else
        (if (draft.disclosed) @as(Text, "m.disclosed") else "m.undisclosed"));
    try json.objectField("max_selections");
    try json.write(draft.max_selections);
    try json.objectField("question");
    try json.beginObject();
    try writeText(json, draft.question, draft.unstable, false);
    try json.endObject();
    try json.objectField("answers");
    try json.beginArray();
    for (draft.answers) |answer| {
        try json.beginObject();
        try json.objectField(if (draft.unstable) "id" else "m.id");
        try json.write(answer.id);
        try writeText(json, answer.text, draft.unstable, false);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try json.endObject();
}

/// `both` formats where a client without polls looks for a text.
fn writeText(json: *std.json.Stringify, text: Text, unstable: bool, both: bool) !void {
    if (!unstable) {
        try json.objectField("m.text");
        try json.write(&[_]struct { body: Text }{.{ .body = text }});
    }
    if (unstable or both) {
        try json.objectField("org.matrix.msc1767.text");
        try json.write(text);
    }
}

pub fn responseJson(a: std.mem.Allocator, response: Response) error{OutOfMemory}![]u8 {
    const relation = .{ .rel_type = "m.reference", .event_id = response.event_id };
    if (response.unstable) return std.json.Stringify.valueAlloc(a, .{
        .@"m.relates_to" = relation,
        .@"org.matrix.msc3381.poll.response" = .{ .answers = response.selections },
    }, .{});
    return std.json.Stringify.valueAlloc(a, .{ .@"m.relates_to" = relation, .@"m.selections" = response.selections }, .{});
}

pub fn endJson(a: std.mem.Allocator, end: End) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeEnd(&json, end) catch return error.OutOfMemory;
    return out.written();
}

fn writeEnd(json: *std.json.Stringify, end: End) !void {
    try json.beginObject();
    try json.objectField("m.relates_to");
    try json.write(.{ .rel_type = "m.reference", .event_id = end.event_id });
    try writeText(json, end.summary, end.unstable, true);
    try json.objectField(if (end.unstable) unstable_prefix ++ "end" else "m.poll.results");
    try json.beginObject();
    if (!end.unstable) for (end.results) |entry| {
        try json.objectField(entry.id);
        try json.write(entry.votes);
    };
    try json.endObject();
    try json.endObject();
}

const Case = struct {
    arena: std.heap.ArenaAllocator,
    replies: Replies = .{},
    start: Value = .null,
    count: usize = 0,

    const tea_or_milk: Draft = .{ .question = "What?", .answers = &.{ .{ .id = "t", .text = "Tea" }, .{ .id = "m", .text = "Milk" } } };

    fn init(draft: Draft) !Case {
        var self: Case = .{ .arena = .init(std.testing.allocator) };
        errdefer self.arena.deinit();
        self.start = try self.value(try startJson(self.arena.allocator(), draft));
        return self;
    }

    fn value(self: *Case, json: Text) !Value {
        return std.json.parseFromSliceLeaky(Value, self.arena.allocator(), json, .{ .parse_numbers = false });
    }

    fn add(self: *Case, kind: Text, sender: Text, ts: i64, content: Text) !void {
        const a = self.arena.allocator();
        const json = try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"sender\":\"{s}\",\"origin_server_ts\":{d},\"content\":{s}}}", .{ kind, sender, ts, content });
        self.count += 1;
        try self.replies.add(a, try self.value(json), self.count);
    }

    fn vote(self: *Case, sender: Text, ts: i64, selections: []const Text) !void {
        try self.add("m.poll.response", sender, ts, try responseJson(self.arena.allocator(), .{ .event_id = "$p", .selections = selections }));
    }

    fn end(self: *Case, sender: Text, ts: i64) !void {
        try self.add("m.poll.end", sender, ts, try endJson(self.arena.allocator(), .{ .event_id = "$p", .summary = "over" }));
    }

    fn get(self: *Case) !Poll {
        return (try self.replies.poll(self.arena.allocator(), "$p", "@a:x", self.start, "@me:x", &.{"@mod:x"})).?.poll;
    }

    fn expect(self: *Case, voters: usize, votes: []const usize) !void {
        const poll = try self.get();
        try std.testing.expectEqual(voters, poll.voters);
        for (poll.answers, votes) |answer, wanted| try std.testing.expectEqual(wanted, answer.votes);
    }
};

test "a poll reads back in both formats, and its events have a text for clients without polls" {
    for ([_]bool{ false, true }) |unstable| {
        var draft = Case.tea_or_milk;
        draft.unstable = unstable;
        draft.disclosed = false;
        var case = try Case.init(draft);
        defer case.arena.deinit();
        const poll = try case.get();
        try std.testing.expectEqualStrings("What?", poll.question);
        try std.testing.expectEqualStrings("Milk", poll.answers[1].text);
        try std.testing.expect(!poll.disclosed and poll.unstable == unstable and poll.max_selections == 1);
        try std.testing.expectEqualStrings("What?\n1. Tea\n2. Milk", textOf(case.start).?);
        try std.testing.expectEqual(!unstable, field(case.start, "m.text") != null);
    }
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        \\{"m.text":[{"body":"What?\n1. Tea\n2. Milk"}],"org.matrix.msc1767.text":"What?\n1. Tea\n2. Milk","m.poll":{"kind":"m.disclosed","max_selections":1,"question":{"m.text":[{"body":"What?"}]},"answers":[{"m.id":"t","m.text":[{"body":"Tea"}]},{"m.id":"m","m.text":[{"body":"Milk"}]}]}}
    , try startJson(a, Case.tea_or_milk));
    try std.testing.expectEqualStrings(
        \\{"m.relates_to":{"rel_type":"m.reference","event_id":"$p"},"m.text":[{"body":"over"}],"org.matrix.msc1767.text":"over","m.poll.results":{"t":2}}
    , try endJson(a, .{ .event_id = "$p", .summary = "over", .results = &.{.{ .id = "t", .votes = 2 }} }));
    try std.testing.expectEqualStrings(
        \\{"m.relates_to":{"rel_type":"m.reference","event_id":"$p"},"org.matrix.msc3381.poll.response":{"answers":["t"]}}
    , try responseJson(a, .{ .event_id = "$p", .selections = &.{"t"}, .unstable = true }));
}

test "the latest vote of each user counts, an empty or unknown one counts for nothing" {
    var case = try Case.init(Case.tea_or_milk);
    defer case.arena.deinit();
    try case.vote("@b:x", 5, &.{"t"});
    try case.vote("@c:x", 5, &.{"t"});
    // Came later, was sent earlier.
    try case.vote("@b:x", 4, &.{"m"});
    try case.expect(2, &.{ 2, 0 });
    // Only the first counts, as one answer can be chosen.
    try case.vote("@b:x", 6, &.{ "m", "t" });
    try case.vote("@me:x", 6, &.{"m"});
    try case.expect(3, &.{ 1, 2 });
    try std.testing.expect((try case.get()).answers[1].mine);
    try case.vote("@me:x", 7, &.{});
    try case.vote("@c:x", 7, &.{"other"});
    try case.expect(1, &.{ 0, 1 });
    try std.testing.expect(!(try case.get()).hasVoted());
    // The unstable format of other clients.
    try case.add(unstable_prefix ++ "response", "@d:x", 8, try responseJson(case.arena.allocator(), .{ .event_id = "$p", .selections = &.{"t"}, .unstable = true }));
    try case.expect(2, &.{ 1, 1 });
}

test "the creator or a moderator ends a poll, and later votes and edits do not count" {
    var case = try Case.init(Case.tea_or_milk);
    defer case.arena.deinit();
    const a = case.arena.allocator();
    try case.vote("@b:x", 5, &.{"t"});
    try case.end("@b:x", 6);
    try std.testing.expect(!(try case.get()).ended);
    try case.end("@mod:x", 20);
    try case.end("@a:x", 10);
    try case.vote("@c:x", 11, &.{"m"});
    try case.vote("@b:x", 15, &.{"m"});
    // Sent in time, but arrived late.
    try case.vote("@d:x", 9, &.{"t"});
    var draft = Case.tea_or_milk;
    draft.question = "Changed";
    try case.add("m.poll.start", "@a:x", 12, try editJson(a, .{ .event_id = "$p", .draft = draft }));
    const poll = try case.get();
    try std.testing.expect(poll.ended);
    try std.testing.expectEqualStrings("What?", poll.question);
    try case.expect(2, &.{ 2, 0 });
    try std.testing.expectEqualStrings("Tea (2 votes)", try poll.result(a));
}

test "only the creator edits a poll, and votes for an answer that is gone do not count" {
    var case = try Case.init(Case.tea_or_milk);
    defer case.arena.deinit();
    const a = case.arena.allocator();
    try case.vote("@b:x", 5, &.{"t"});
    try case.vote("@c:x", 5, &.{"m"});
    const draft: Draft = .{ .question = "Changed", .answers = &.{ .{ .id = "m", .text = "Oat milk" }, .{ .id = "w", .text = "Water" } }, .max_selections = 2 };
    try case.add("m.poll.start", "@b:x", 6, try editJson(a, .{ .event_id = "$p", .draft = draft }));
    try std.testing.expectEqualStrings("What?", (try case.get()).question);
    try case.add("m.poll.start", "@a:x", 7, try editJson(a, .{ .event_id = "$p", .draft = draft }));
    const poll = try case.get();
    try std.testing.expectEqualStrings("Changed", poll.question);
    try std.testing.expectEqualStrings("Oat milk", poll.answers[0].text);
    try case.expect(1, &.{ 1, 0 });
}

test "damaged polls are no polls, and too many or repeated answers are cut" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{ "{}", "{\"m.poll\":1}", "{\"m.poll\":{\"question\":{},\"answers\":[]}}", "{\"m.poll\":{\"question\":{\"m.text\":[{\"body\":\"q\"}]},\"answers\":[{\"m.id\":1}]}}" }) |json| {
        try std.testing.expectEqual(null, try parse(a, try std.json.parseFromSliceLeaky(Value, a, json, .{ .parse_numbers = false })));
    }
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("{\"m.poll\":{\"max_selections\":99,\"kind\":\"m.poll.disclosed\",\"question\":{\"m.text\":[{\"mimetype\":\"text/html\",\"body\":\"<b>\"},{\"body\":\"q\"}]},\"answers\":[{\"m.id\":\"0\",\"body\":\"x\"}");
    for (0..30) |index| try out.writer.print(",{{\"m.id\":\"{d}\",\"m.text\":[{{\"body\":\"a{d}\"}}]}}", .{ index, index });
    try out.writer.writeAll("]}}");
    const poll = (try parse(a, try std.json.parseFromSliceLeaky(Value, a, out.written(), .{ .parse_numbers = false }))).?;
    try std.testing.expectEqualStrings("q", poll.question);
    try std.testing.expect(poll.disclosed and poll.answers.len == max_answers and poll.max_selections == max_answers);
    try std.testing.expectEqualStrings("a1", poll.answers[1].text);
}

test "a click chooses, changes or clears the vote, and the counts follow at once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var poll: Poll = .{ .question = "q", .disclosed = true, .voters = 1, .answers = &.{ .{ .id = "t", .text = "Tea", .votes = 1 }, .{ .id = "m", .text = "Milk" }, .{ .id = "w", .text = "Water" } } };
    poll = try withVote(a, poll, (try choose(a, poll, "m")).?);
    try std.testing.expect(poll.voters == 2 and poll.answers[1].votes == 1 and poll.answers[1].mine and poll.percent(poll.answers[1]) == 50);
    try std.testing.expectEqualStrings("Tea and Milk (1 vote each)", try poll.result(a));
    poll = try withVote(a, poll, (try choose(a, poll, "t")).?);
    try std.testing.expect(poll.voters == 2 and poll.answers[0].votes == 2 and poll.answers[1].votes == 0);
    poll = try withVote(a, poll, (try choose(a, poll, "t")).?);
    try std.testing.expect(poll.voters == 1 and !poll.hasVoted());

    poll.max_selections = 2;
    for ([_]Text{ "t", "m" }) |id| poll = try withVote(a, poll, (try choose(a, poll, id)).?);
    try std.testing.expect(poll.voters == 2 and poll.answers[0].mine and poll.answers[1].mine);
    try std.testing.expectEqual(null, try choose(a, poll, "w"));
    poll = try withVote(a, poll, (try choose(a, poll, "t")).?);
    try std.testing.expect(!poll.answers[0].mine and poll.answers[1].mine and isVote(poll, &.{"m"}));
}
