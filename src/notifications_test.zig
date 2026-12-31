//! What the worker, the dispatcher and the settings do about notifications.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const State = @import("main.zig").State;
const Notify = @import("notify.zig");
const Preferences = @import("Preferences.zig");
const Notifications = @import("ui/Notifications.zig");
const Avatars = @import("ui/Avatars.zig");
const PushRules = @import("client/PushRules.zig");
const session_mod = @import("session.zig");
const Inbox = @import("Inbox.zig");
const Crypto = @import("client/Crypto.zig");
const Notices = @import("client/Notices.zig");
const tests = @import("client/tests.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const TestServer = session_mod.TestServer;
const Party = tests.Party;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";

const rules =
    \\{"global":{"override":[
    \\{"rule_id":".m.rule.master","default":true,"enabled":false,"actions":[]},
    \\{"rule_id":"!muted:matrix.test","default":false,"enabled":true,"actions":[],"conditions":[{"kind":"event_match","key":"room_id","pattern":"!muted:matrix.test"}]},
    \\{"rule_id":".m.rule.is_user_mention","default":true,"enabled":true,"actions":["notify",{"set_tweak":"sound","value":"default"},{"set_tweak":"highlight"}],"conditions":[{"kind":"event_property_contains","key":"content.m\\.mentions.user_ids","value":"@alice:matrix.test"}]},
    \\{"rule_id":".m.rule.suppress_edits","default":true,"enabled":true,"actions":[],"conditions":[{"kind":"event_property_is","key":"content.m\\.relates_to.rel_type","value":"m.replace"}]}
    \\],"room":[{"rule_id":"!quiet:matrix.test","default":false,"enabled":true,"actions":[]}],
    \\"underride":[
    \\{"rule_id":".m.rule.message","default":true,"enabled":true,"actions":["notify"],"conditions":[{"kind":"event_match","key":"type","pattern":"m.room.message"}]},
    \\{"rule_id":".m.rule.encrypted","default":true,"enabled":true,"actions":["notify"],"conditions":[{"kind":"event_match","key":"type","pattern":"m.room.encrypted"}]}
    \\]}}
;

/// Answers the sync after `since = sN` with `batches[N]` once it is released, else with nothing new.
const Script = struct {
    server: TestServer = undefined,
    batches: []const Text,
    released: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator = .init(gpa),
    mutex: std.Io.Mutex = .init,
    /// Turns down every change of the push rules.
    refuse: std.atomic.Value(bool) = .init(false),
    /// "METHOD target body" of every push rule and read marker request.
    log: std.ArrayList(Text) = .empty,

    fn logged(self: *Script, part: Text) usize {
        self.mutex.lockUncancelable(self.server.io);
        defer self.mutex.unlock(self.server.io);
        var total: usize = 0;
        for (self.log.items) |line| total += @intFromBool(std.mem.find(u8, line, part) != null);
        return total;
    }

    fn start(self: *Script) !void {
        try self.server.start(io, unused);
        self.server.request_handler = handle;
    }

    fn deinit(self: *Script) void {
        self.server.deinit();
        self.arena.deinit();
    }

    fn unused(_: *TestServer, _: Text, _: Text, _: Text) TestServer.Reply {
        unreachable;
    }

    fn handle(server: *TestServer, request: TestServer.Request) TestServer.Reply {
        const self: *Script = @fieldParentPtr("server", server);
        if (std.mem.find(u8, request.target, "/sync") != null) {
            var index: usize = 0;
            if (std.mem.find(u8, request.target, "since=s")) |at| {
                index = std.fmt.parseInt(usize, std.mem.sliceTo(request.target[at + "since=s".len ..], '&'), 10) catch 0;
            }
            self.mutex.lockUncancelable(server.io);
            defer self.mutex.unlock(server.io);
            const a = self.arena.allocator();
            const is_released = index < @min(self.released.load(.acquire), self.batches.len);
            const events = if (is_released) self.batches[index] else "";
            const next = index + @intFromBool(is_released);
            const body = std.fmt.allocPrint(a, "{{\"next_batch\":\"s{d}\"{s}{s}}}", .{ next, if (events.len == 0) "" else ",", events }) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
            return .{ .status = "200 OK", .body = body };
        }
        if (std.mem.find(u8, request.target, "/pushrules/") != null or std.mem.find(u8, request.target, "/read_markers") != null) {
            self.mutex.lockUncancelable(server.io);
            defer self.mutex.unlock(server.io);
            const a = self.arena.allocator();
            const line = std.fmt.allocPrint(a, "{s} {s} {s}", .{ request.method, request.target, request.body }) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
            self.log.append(a, line) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
            if (self.refuse.load(.acquire)) return .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
            // The server has no rule to delete.
            if (std.mem.eql(u8, request.method, "DELETE")) return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"none\"}" };
            return .{ .status = "200 OK", .body = "{}" };
        }
        if (std.mem.find(u8, request.target, "/messages") != null) {
            return .{ .status = "200 OK", .body = comptime "{\"start\":\"p1\",\"end\":\"p0\",\"chunk\":[" ++ said("y", "older") ++ "]}" };
        }
        if (std.mem.find(u8, request.target, "/keys/") != null) return .{ .status = "200 OK", .body = "{\"one_time_key_counts\":{}}" };
        return .{ .status = "404 Not Found", .body = "{}" };
    }
};

inline fn member(comptime user: Text, comptime name: Text) Text {
    return "{\"type\":\"m.room.member\",\"state_key\":\"" ++ user ++ "\",\"sender\":\"" ++ user ++ "\",\"event_id\":\"$m" ++ name ++ "\",\"origin_server_ts\":1,\"content\":{\"membership\":\"join\",\"displayname\":\"" ++ name ++ "\"}}";
}

inline fn roomState(comptime name: Text) Text {
    return "\"state\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$n" ++ name ++ "\",\"origin_server_ts\":1,\"content\":{\"name\":\"" ++ name ++ "\"}}," ++ member(alice, "Alice") ++ "," ++ member(bob, "Bob") ++ "]}";
}

inline fn text(comptime id: Text, comptime sender: Text, comptime content: Text) Text {
    return "{\"type\":\"m.room.message\",\"sender\":\"" ++ sender ++ "\",\"event_id\":\"$" ++ id ++ "\",\"origin_server_ts\":1000,\"content\":" ++ content ++ "}";
}

inline fn said(comptime id: Text, comptime body: Text) Text {
    return text(id, bob, "{\"msgtype\":\"m.text\",\"body\":\"" ++ body ++ "\"}");
}

inline fn room(comptime id: Text, comptime events: Text) Text {
    return "\"!" ++ id ++ ":matrix.test\":{\"timeline\":{\"events\":[" ++ events ++ "]}}";
}

inline fn joined(comptime rooms: Text) Text {
    return "\"rooms\":{\"join\":{" ++ rooms ++ "}}";
}

const room_names = [_]Text{ "plain", "muted", "quiet", "other", "fourth" };

inline fn initialBatch() Text {
    comptime var rooms: Text = "";
    inline for (room_names, 0..) |name, index| {
        rooms = rooms ++ (if (index == 0) "" else ",") ++ "\"!" ++ name ++ ":matrix.test\":{" ++ roomState(name) ++ ",\"timeline\":{\"events\":[" ++ said("old" ++ name, "history") ++ "]}}";
    }
    return "\"account_data\":{\"events\":[{\"type\":\"m.push_rules\",\"content\":" ++ rules ++ "}]}," ++ joined(rooms);
}

/// Signs in, takes the initial sync, then returns what each later batch notifies.
const Harness = struct {
    script: Script,
    party: Party,

    fn start(self: *Harness, batches: []const Text) !void {
        self.script = .{ .batches = batches };
        try self.script.start();
        errdefer self.script.deinit();
        try self.party.start(&self.script.server, alice, "A", false);
        try self.party.sync(1);
        try std.testing.expectEqual(0, self.party.worker.notices.items.len);
    }

    fn deinit(self: *Harness) void {
        self.party.deinit();
        self.script.deinit();
    }

    /// The caller frees the result with `Notices.free`.
    fn next(self: *Harness) !Notices.List {
        _ = self.script.released.fetchAdd(1, .release);
        // The request in flight may be older than the release.
        try self.party.sync(2);
        defer self.party.worker.notices = .empty;
        return self.party.worker.notices;
    }

    fn expectNothing(self: *Harness) !void {
        var list = try self.next();
        defer Notices.free(&list);
        for (list.items) |notice| try std.testing.expectEqual(.read, notice.kind);
    }
};

test "one notification per room and batch carries the count and the latest message" {
    var h: Harness = undefined;
    try h.start(&.{ initialBatch(), joined(room("plain", said("a", "first") ++ "," ++ said("b", "line one\\nline\\u0007 two\\u202e"))) });
    defer h.deinit();
    var list = try h.next();
    defer Notices.free(&list);
    try std.testing.expectEqual(1, list.items.len);
    const notice = list.items[0];
    try std.testing.expectEqual(.message, notice.kind);
    try std.testing.expectEqualStrings("!plain:matrix.test", notice.room_id);
    try std.testing.expectEqualStrings("plain", notice.room);
    try std.testing.expectEqualStrings("Bob", notice.sender);
    try std.testing.expectEqualStrings("line one line two", notice.body);
    try std.testing.expectEqual(2, notice.count);
    try std.testing.expect(!notice.sound);
}

test "muted rooms stay silent, and mention only rooms notify mentions with their sound" {
    const mention = text("q", bob, "{\"msgtype\":\"m.text\",\"body\":\"ping\",\"m.mentions\":{\"user_ids\":[\"@alice:matrix.test\"]}}");
    var h: Harness = undefined;
    try h.start(&.{
        initialBatch(),
        joined(room("muted", text("x", bob, "{\"msgtype\":\"m.text\",\"body\":\"muted mention\",\"m.mentions\":{\"user_ids\":[\"@alice:matrix.test\"]}}")) ++ "," ++ room("quiet", said("y", "not for you"))),
        joined(room("quiet", mention)),
    });
    defer h.deinit();
    try h.expectNothing();
    var list = try h.next();
    defer Notices.free(&list);
    try std.testing.expectEqual(1, list.items.len);
    try std.testing.expectEqualStrings("ping", list.items[0].body);
    try std.testing.expect(list.items[0].sound);
}

/// Notifies one-to-one chats only, as an account does that asks for mentions and direct messages.
const direct_rules =
    \\{"global":{"underride":[
    \\{"rule_id":".m.rule.encrypted_room_one_to_one","default":true,"enabled":true,"actions":["notify",{"set_tweak":"sound","value":"default"}],"conditions":[{"kind":"room_member_count","is":"2"},{"kind":"event_match","key":"type","pattern":"m.room.encrypted"}]},
    \\{"rule_id":".m.rule.room_one_to_one","default":true,"enabled":true,"actions":["notify",{"set_tweak":"sound","value":"default"}],"conditions":[{"kind":"room_member_count","is":"2"},{"kind":"event_match","key":"type","pattern":"m.room.message"}]},
    \\{"rule_id":".m.rule.message","default":true,"enabled":false,"actions":["notify"],"conditions":[{"kind":"event_match","key":"type","pattern":"m.room.message"}]},
    \\{"rule_id":".m.rule.encrypted","default":true,"enabled":false,"actions":["notify"],"conditions":[{"kind":"event_match","key":"type","pattern":"m.room.encrypted"}]}
    \\]}}
;

inline fn pushRules(comptime content: Text) Text {
    return "\"account_data\":{\"events\":[{\"type\":\"m.push_rules\",\"content\":" ++ content ++ "}]}";
}

test "a private chat notifies while the server knows too few of its members" {
    const summary = "\"summary\":{\"m.joined_member_count\":";
    const chat = "\"!dm:matrix.test\":{\"state\":{\"events\":[" ++ member(alice, "Alice") ++ "]}";
    // A summary from before the other one joined, then none at all with their member event missing.
    inline for ([_]Text{ "," ++ summary ++ "1}", "" }) |stale| {
        var h: Harness = undefined;
        try h.start(&.{
            pushRules(direct_rules) ++ "," ++ joined(chat ++ stale ++ "}"),
            joined(room("dm", said("a", "hello"))),
            // Three people are no private chat.
            joined("\"!dm:matrix.test\":{" ++ summary ++ "3},\"timeline\":{\"events\":[" ++ said("b", "hello all") ++ "]}}"),
        });
        defer h.deinit();
        var list = try h.next();
        defer Notices.free(&list);
        try std.testing.expectEqual(1, list.items.len);
        try std.testing.expectEqualStrings("hello", list.items[0].body);
        try std.testing.expect(list.items[0].sound);
        try h.expectNothing();
    }
}

test "messages and invites notify by the default rules until the server sends some" {
    var h: Harness = undefined;
    try h.start(&.{
        joined("\"!dm:matrix.test\":{" ++ roomState("dm") ++ "}"),
        joined(room("dm", said("a", "hello"))),
        joined(room("dm", text("b", bob, "{\"msgtype\":\"m.notice\",\"body\":\"automatic\"}"))),
    });
    defer h.deinit();
    var list = try h.next();
    defer Notices.free(&list);
    try std.testing.expectEqual(1, list.items.len);
    try std.testing.expect(list.items[0].sound);
    try h.expectNothing();
}

inline fn invited(comptime id: Text, comptime content: Text) Text {
    return "\"rooms\":{\"invite\":{\"!" ++ id ++ ":matrix.test\":{\"invite_state\":{\"events\":[" ++
        "{\"type\":\"m.room.member\",\"state_key\":\"" ++ bob ++ "\",\"sender\":\"" ++ bob ++ "\",\"content\":{\"membership\":\"join\",\"displayname\":\"Bob\"}}," ++
        "{\"type\":\"m.room.member\",\"state_key\":\"" ++ alice ++ "\",\"sender\":\"" ++ bob ++ "\",\"content\":" ++ content ++ "}]}}}}";
}

test "an invite to a private chat notifies, and one from an ignored user does not" {
    const invite_rules =
        \\{"global":{"override":[{"rule_id":".m.rule.invite_for_me","default":true,"enabled":true,"actions":["notify",{"set_tweak":"sound","value":"default"}],"conditions":[{"kind":"event_match","key":"type","pattern":"m.room.member"},{"kind":"event_match","key":"content.membership","pattern":"invite"},{"kind":"event_match","key":"state_key","pattern":"@alice:matrix.test"}]}]}}
    ;
    const direct = invited("dm", "{\"membership\":\"invite\",\"is_direct\":true}");
    const ignored = "\"account_data\":{\"events\":[{\"type\":\"m.ignored_user_list\",\"content\":{\"ignored_users\":{\"@bob:matrix.test\":{}}}}]},";
    var h: Harness = undefined;
    try h.start(&.{ pushRules(invite_rules), direct, ignored ++ invited("other", "{\"membership\":\"invite\"}") });
    defer h.deinit();
    var list = try h.next();
    defer Notices.free(&list);
    try std.testing.expectEqual(1, list.items.len);
    const notice = list.items[0];
    try std.testing.expectEqual(.invite, notice.kind);
    try std.testing.expectEqualStrings("!dm:matrix.test", notice.room_id);
    try std.testing.expectEqualStrings("Bob", notice.room);
    try std.testing.expectEqualStrings("Bob", notice.sender);
    try std.testing.expect(notice.sound);
    try h.expectNothing();
}

test "an encrypted private chat notifies when only the rule for encrypted ones is on" {
    if (!Crypto.enabled) return;
    const secret = "!secret:matrix.test";
    var hub: TestHomeserver = undefined;
    try hub.start(&.{.{ .id = secret, .encrypted = true, .members = &.{ alice, bob } }});
    defer hub.deinit();
    hub.push_rules =
        \\{"global":{"underride":[{"rule_id":".m.rule.encrypted_room_one_to_one","default":true,"enabled":true,"actions":["notify"],"conditions":[{"kind":"room_member_count","is":"2"},{"kind":"event_match","key":"type","pattern":"m.room.encrypted"}]}]}}
    ;
    var a: Party = undefined;
    var b: Party = undefined;
    try hub.register(alice, "A");
    try a.start(&hub.server, alice, "A", false);
    defer a.deinit();
    try hub.register(bob, "B");
    try b.start(&hub.server, bob, "B", false);
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    Notices.free(&a.worker.notices);
    try b.send(secret, "synthetic secret text");
    try a.sync(2);
    try std.testing.expectEqual(1, a.worker.notices.items.len);
    try std.testing.expectEqualStrings("synthetic secret text", a.worker.notices.items[0].body);
}

test "own events, read events, redacted events, edits and duplicates notify nothing" {
    var h: Harness = undefined;
    try h.start(&.{
        initialBatch(),
        // Own message, which also reads what came before it.
        joined(room("plain", said("a", "before my answer") ++ "," ++ text("b", alice, "{\"msgtype\":\"m.text\",\"body\":\"mine\"}"))),
        // Read on another device.
        joined("\"!plain:matrix.test\":{\"timeline\":{\"events\":[" ++ said("c", "read elsewhere") ++ "]},\"ephemeral\":{\"events\":[{\"type\":\"m.receipt\",\"content\":{\"$c\":{\"m.read.private\":{\"@alice:matrix.test\":{\"ts\":2}}}}}]}}"),
        joined("\"!plain:matrix.test\":{\"timeline\":{\"events\":[" ++ said("d", "fully read") ++ "]},\"account_data\":{\"events\":[{\"type\":\"m.fully_read\",\"content\":{\"event_id\":\"$d\"}}]}}"),
        joined(room("plain", said("e", "regretted") ++ ",{\"type\":\"m.room.redaction\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$r\",\"origin_server_ts\":3,\"redacts\":\"$e\",\"content\":{}}," ++
            "{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$f\",\"origin_server_ts\":3,\"content\":{},\"unsigned\":{\"redacted_because\":{}}}")),
        joined(room("plain", text("g", bob, "{\"msgtype\":\"m.text\",\"body\":\"* fixed\",\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$a\"}}"))),
        // Sent again by the server.
        joined(room("plain", said("a", "before my answer") ++ "," ++ said("c", "read elsewhere"))),
        // Joining a room brings its history.
        joined("\"!new:matrix.test\":{\"timeline\":{\"events\":[" ++ said("h", "old talk") ++ "," ++ member(alice, "Alice") ++ "]}}"),
    });
    defer h.deinit();
    for (0..7) |_| try h.expectNothing();
}

test "reading elsewhere closes the notification of the room" {
    var h: Harness = undefined;
    try h.start(&.{
        initialBatch(),
        joined("\"!plain:matrix.test\":{\"ephemeral\":{\"events\":[{\"type\":\"m.receipt\",\"content\":{\"$oldplain\":{\"m.read\":{\"@alice:matrix.test\":{\"ts\":2}}}}}]}}"),
    });
    defer h.deinit();
    var list = try h.next();
    defer Notices.free(&list);
    try std.testing.expectEqual(1, list.items.len);
    try std.testing.expectEqual(.read, list.items[0].kind);
    try std.testing.expectEqualStrings("!plain:matrix.test", list.items[0].room_id);
}

test "the first sync after a restart notifies nothing, and later ones do" {
    var h: Harness = undefined;
    try h.start(&.{ initialBatch(), joined(room("plain", said("a", "while away"))), joined(room("plain", said("b", "live"))) });
    defer h.deinit();
    h.party.restart();
    try h.expectNothing();
    try std.testing.expectEqual(0, h.party.worker.notices.items.len);
    var list = try h.next();
    defer Notices.free(&list);
    try std.testing.expectEqual(1, list.items.len);
    try std.testing.expectEqualStrings("live", list.items[0].body);
}

test "history fetched by backfill notifies nothing" {
    var h: Harness = undefined;
    try h.start(&.{ initialBatch(), "\"rooms\":{\"join\":{\"!plain:matrix.test\":{\"timeline\":{\"limited\":true,\"prev_batch\":\"p1\",\"events\":[" ++ said("z", "newest") ++ "]}}}}" });
    defer h.deinit();
    var live = try h.next();
    Notices.free(&live);
    try h.party.expectOutcome(.{ .backfill_room = .{ .room_id = "!plain:matrix.test" } }, .backfilled);
    try h.party.sync(1);
    try std.testing.expectEqual(0, h.party.worker.notices.items.len);
}

test "encrypted messages notify their decrypted text, and mention only rooms see encrypted mentions" {
    if (!Crypto.enabled) return;
    const secret = "!secret:matrix.test";
    const quiet = "!quiet:matrix.test";
    var hub: TestHomeserver = undefined;
    try hub.start(&.{
        .{ .id = secret, .encrypted = true, .members = &.{ alice, bob } },
        .{ .id = quiet, .encrypted = true, .members = &.{ alice, bob } },
    });
    defer hub.deinit();
    hub.push_rules = rules;
    var a: Party = undefined;
    var b: Party = undefined;
    try hub.register(alice, "A");
    try a.start(&hub.server, alice, "A", false);
    defer a.deinit();
    try hub.register(bob, "B");
    try b.start(&hub.server, bob, "B", false);
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    Notices.free(&a.worker.notices);

    try b.send(secret, "synthetic secret text");
    try b.send(quiet, "nobody is mentioned");
    try a.sync(2);
    try std.testing.expectEqual(1, a.worker.notices.items.len);
    try std.testing.expectEqualStrings(secret, a.worker.notices.items[0].room_id);
    try std.testing.expectEqualStrings("synthetic secret text", a.worker.notices.items[0].body);
}

fn testNotice(room_id: Text, count: u32, sound: bool) !Notices.Notice {
    const zeroing = session_mod.zeroing_gpa;
    return .{
        .kind = .message,
        .room_id = try zeroing.dupe(u8, room_id),
        .room = try zeroing.dupe(u8, "Secret project"),
        .sender = try zeroing.dupe(u8, "Morgan"),
        .body = try zeroing.dupe(u8, "the launch is on Friday"),
        .count = count,
        .sound = sound,
    };
}

const Settings = @import("ui/Settings.zig");

/// The dispatcher with a fake adapter. `deliver` runs until every call was made.
const Desk = struct {
    fake: Notify.Fake = .{},
    notifications: Notifications = .{},
    settings: Settings = .{},

    fn deinit(self: *Desk) void {
        self.notifications.deinit(io);
        self.fake.deinit();
    }

    fn receive(self: *Desk, notices: []const Notices.Notice, visible: ?Text) !void {
        self.notifications.adapter = self.fake.notify();
        var list: Notices.List = .empty;
        try list.appendSlice(session_mod.zeroing_gpa, notices);
        self.notifications.receive(&list, &self.settings, visible);
        try self.deliver();
    }

    fn deliver(self: *Desk) !void {
        for (0..2000) |_| {
            self.notifications.pump(io, null);
            if (!self.notifications.isBusy()) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }
};

test "generic alerts pass no room, sender or text to the adapter" {
    var desk: Desk = .{};
    defer desk.deinit();
    try desk.receive(&.{ try testNotice("!a:x", 1, true), try testNotice("!b:x", 2, false) }, null);
    try std.testing.expectEqual(2, desk.fake.shown.items.len);
    for (desk.fake.shown.items) |shown| {
        try std.testing.expectEqualStrings("Zatrix", shown.summary);
        for ([_]Text{ "Secret", "Morgan", "launch", "!a:x" }) |private| {
            try std.testing.expect(std.mem.find(u8, shown.body, private) == null);
        }
    }
    try std.testing.expectEqualStrings("New message", desk.fake.shown.items[0].body);
    try std.testing.expectEqualStrings("New messages", desk.fake.shown.items[1].body);
    try std.testing.expect(desk.fake.shown.items[0].sound);
    try std.testing.expect(!desk.fake.shown.items[1].sound);
}

test "names and full content add what the user chose, and the sound toggle silences" {
    var desk: Desk = .{ .settings = .{ .notification_mode = 1, .notification_sounds = false } };
    defer desk.deinit();
    try desk.receive(&.{try testNotice("!a:x", 1, true)}, null);
    try std.testing.expectEqualStrings("Morgan (Secret project)", desk.fake.shown.items[0].summary);
    try std.testing.expectEqualStrings("New message", desk.fake.shown.items[0].body);
    try std.testing.expect(!desk.fake.shown.items[0].sound);
    desk.settings.notification_mode = 2;
    try desk.receive(&.{try testNotice("!a:x", 3, false)}, null);
    try std.testing.expectEqualStrings("the launch is on Friday (+2 more)", desk.fake.shown.items[1].body);
    // The second one takes the place of the first.
    try std.testing.expectEqual(desk.fake.shown.items[0].id, desk.fake.shown.items[1].replaces);
}

test "an invite says so, and who sent it only if names are allowed" {
    var desk: Desk = .{};
    defer desk.deinit();
    var notice = try testNotice("!a:x", 1, false);
    notice.kind = .invite;
    try desk.receive(&.{notice}, null);
    try std.testing.expectEqualStrings("New invite", desk.fake.shown.items[0].body);
    notice = try testNotice("!a:x", 1, false);
    notice.kind = .invite;
    desk.settings.notification_mode = 1;
    try desk.receive(&.{notice}, null);
    try std.testing.expectEqualStrings("Morgan invited you", desk.fake.shown.items[1].body);
}

test "the visible room, a disabled setting and a failing server show nothing" {
    var desk: Desk = .{};
    defer desk.deinit();
    try desk.receive(&.{try testNotice("!a:x", 1, false)}, "!a:x");
    desk.settings.desktop_notifications = false;
    try desk.receive(&.{try testNotice("!b:x", 1, false)}, null);
    try std.testing.expectEqual(0, desk.fake.shown.items.len);
    desk.settings.desktop_notifications = true;
    desk.fake.fail = true;
    try desk.receive(&.{try testNotice("!b:x", 1, false)}, null);
    try std.testing.expect(desk.notifications.failed);
}

test "reading a room, opening it and signing out close its notification" {
    var desk: Desk = .{};
    defer desk.deinit();
    try desk.receive(&.{ try testNotice("!a:x", 1, false), try testNotice("!b:x", 1, false), try testNotice("!c:x", 1, false) }, null);
    try desk.receive(&.{.{ .kind = .read, .room_id = try session_mod.zeroing_gpa.dupe(u8, "!a:x") }}, null);
    try std.testing.expectEqualSlices(u32, &.{1}, desk.fake.closed.items);
    try desk.receive(&.{}, "!b:x");
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, desk.fake.closed.items);
    desk.notifications.signOut(io);
    try desk.deliver();
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, desk.fake.closed.items);
}

fn expectTarget(desk: *Desk, expected: ?Text) !void {
    try desk.deliver();
    try std.testing.expectEqual(expected != null, desk.notifications.wants_window);
    const target = desk.notifications.target orelse return std.testing.expectEqual(null, expected);
    try std.testing.expectEqualStrings(expected.?, if (target == .room) target.room else "");
    desk.notifications.forgetTarget();
    desk.notifications.wants_window = false;
}

test "a click leads to the room of its notification and takes the notification away" {
    var desk: Desk = .{};
    defer desk.deinit();
    try desk.receive(&.{ try testNotice("!a:x", 1, false), try testNotice("!b:x", 1, false) }, null);
    try expectTarget(&desk, null);
    desk.fake.activate(2);
    try expectTarget(&desk, "!b:x");
    try std.testing.expectEqualSlices(u32, &.{2}, desk.fake.closed.items);
    // A second click on the same one, and those of other programs.
    for ([_]u32{ 2, 0, 77 }) |id| desk.fake.activate(id);
    try expectTarget(&desk, null);
    // The latest click counts, also if it comes while the next notification is on its way.
    try desk.receive(&.{try testNotice("!b:x", 1, false)}, null);
    const newest = desk.fake.shown.items[2].id;
    desk.fake.activate(1);
    desk.fake.activate(newest);
    try expectTarget(&desk, "!b:x");
}

test "a click that comes before the call for its notification has returned still counts" {
    var desk: Desk = .{};
    defer desk.deinit();
    desk.notifications.adapter = desk.fake.notify();
    var list: Notices.List = .empty;
    try list.append(session_mod.zeroing_gpa, try testNotice("!a:x", 1, false));
    desk.notifications.receive(&list, &desk.settings, null);
    desk.notifications.pump(io, null);
    for (0..10_000) |_| {
        if (desk.notifications.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    // The system knows it, and the dispatcher not yet.
    try std.testing.expectEqual(0, desk.notifications.ids.count());
    desk.notifications.done.store(false, .release);
    desk.fake.activate(1);
    try std.testing.expect(!desk.notifications.settle(io));
    try std.testing.expectEqual(null, desk.notifications.target);
    desk.notifications.done.store(true, .release);
    try expectTarget(&desk, "!a:x");
}

test "a dismissed notification is forgotten, and all are when the server goes away" {
    var desk: Desk = .{};
    defer desk.deinit();
    try desk.receive(&.{ try testNotice("!a:x", 1, false), try testNotice("!b:x", 1, false), try testNotice("!c:x", 1, false) }, null);
    for ([_]u32{ 1, 1, 77 }) |id| desk.fake.dismiss(id);
    desk.fake.activate(1);
    try expectTarget(&desk, null);
    try std.testing.expectEqual(2, desk.notifications.ids.count());
    // The next one is new and takes no place.
    try desk.receive(&.{try testNotice("!a:x", 1, false)}, null);
    try std.testing.expectEqual(0, desk.fake.shown.items[3].replaces);
    desk.fake.events.push(.reset);
    desk.fake.activate(2);
    try expectTarget(&desk, null);
    try std.testing.expectEqual(0, desk.notifications.ids.count());
    // Nothing of another program is closed.
    try std.testing.expectEqual(0, desk.fake.closed.items.len);
}

test "no click from before signing out leads anywhere" {
    var desk: Desk = .{};
    defer desk.deinit();
    try desk.receive(&.{ try testNotice("!a:x", 1, false), try testNotice("!b:x", 1, false), try testNotice("!c:x", 1, false) }, null);
    // One is followed too late, one is not taken in yet, and one comes before the notification is closed.
    desk.fake.activate(1);
    try std.testing.expect(desk.notifications.settle(io));
    try std.testing.expect(desk.notifications.target != null);
    desk.fake.activate(2);
    desk.notifications.signOut(io);
    desk.fake.activate(3);
    try expectTarget(&desk, null);
    try std.testing.expectEqual(0, desk.notifications.ids.count());
    try std.testing.expectEqual(3, desk.fake.closed.items.len);
    for (1..4) |id| desk.fake.activate(@intCast(id));
    try expectTarget(&desk, null);
    // The next account may be in the same room.
    try desk.receive(&.{try testNotice("!a:x", 1, false)}, null);
    desk.fake.activate(desk.fake.shown.items[3].id);
    try expectTarget(&desk, "!a:x");
}

test "more rooms than the cap become one summary without names" {
    var desk: Desk = .{ .settings = .{ .notification_mode = 2 } };
    defer desk.deinit();
    try desk.receive(&.{ try testNotice("!a:x", 2, false), try testNotice("!b:x", 1, true), try testNotice("!c:x", 1, false), try testNotice("!d:x", 1, false), try testNotice("!e:x", 9, false) }, "!e:x");
    try std.testing.expectEqual(1, desk.fake.shown.items.len);
    try std.testing.expectEqualStrings("Zatrix", desk.fake.shown.items[0].summary);
    try std.testing.expectEqualStrings("5 new messages in 4 rooms", desk.fake.shown.items[0].body);
    try std.testing.expect(desk.fake.shown.items[0].sound);
    desk.fake.activate(1);
    try expectTarget(&desk, "");
}

test "the room mode comes from the synced rules" {
    var h: Harness = undefined;
    try h.start(&.{initialBatch()});
    defer h.deinit();
    var found: usize = 0;
    for (h.party.worker.rooms.items) |item| {
        const expected: PushRules.Mode = if (std.mem.eql(u8, item.title, "muted")) .mute else if (std.mem.eql(u8, item.title, "quiet")) .mentions else .default;
        try std.testing.expectEqual(expected, item.notify_mode.?);
        found += 1;
    }
    try std.testing.expectEqual(room_names.len, found);
}

test "changing a room mode sends the rule requests of the specification" {
    var h: Harness = undefined;
    try h.start(&.{initialBatch()});
    defer h.deinit();
    const Case = struct { room: Text, mode: PushRules.Mode, requests: []const Text };
    const base = " /_matrix/client/v3/pushrules/global/";
    const plain = "%21plain%3Amatrix.test";
    const muted = "%21muted%3Amatrix.test";
    for ([_]Case{
        .{ .room = "!plain:matrix.test", .mode = .mute, .requests = &.{
            "PUT" ++ base ++ "override/" ++ plain ++ " {\"actions\":[],\"conditions\":[{\"kind\":\"event_match\",\"key\":\"room_id\",\"pattern\":\"!plain:matrix.test\"}]}",
            "PUT" ++ base ++ "override/" ++ plain ++ "/enabled {\"enabled\":true}",
            "DELETE" ++ base ++ "room/" ++ plain ++ " ",
        } },
        .{ .room = "!muted:matrix.test", .mode = .all, .requests = &.{
            "PUT" ++ base ++ "room/" ++ muted ++ " {\"actions\":[\"notify\",{\"set_tweak\":\"sound\",\"value\":\"default\"}]}",
            "PUT" ++ base ++ "room/" ++ muted ++ "/enabled {\"enabled\":true}",
            "DELETE" ++ base ++ "override/" ++ muted ++ " ",
        } },
        .{ .room = "!plain:matrix.test", .mode = .mentions, .requests = &.{
            "PUT" ++ base ++ "room/" ++ plain ++ " {\"actions\":[]}",
            "PUT" ++ base ++ "room/" ++ plain ++ "/enabled {\"enabled\":true}",
            "DELETE" ++ base ++ "override/" ++ plain ++ " ",
        } },
        .{ .room = "!plain:matrix.test", .mode = .default, .requests = &.{
            "DELETE" ++ base ++ "room/" ++ plain ++ " ",
            "DELETE" ++ base ++ "override/" ++ plain ++ " ",
        } },
    }) |case| {
        h.script.log.clearRetainingCapacity();
        try h.party.expectOutcome(.{ .set_room_notifications = .{ .room_id = case.room, .mode = case.mode } }, .done);
        try std.testing.expectEqual(case.requests.len, h.script.log.items.len);
        for (case.requests, h.script.log.items) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
}

/// The whole app signed in to the script server, with a fake notification adapter.
const App = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    script: Script,
    fake: Notify.Fake = .{},
    state: State,
    tester: ui.Tester,

    fn start(self: *App, batches: []const Text) !void {
        self.fake = .{};
        self.tmp = std.testing.tmpDir(.{});
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.script = .{ .batches = batches };
        try self.script.start();
        var url: [64]u8 = undefined;
        self.state = .{ .io = io, .data_root = self.root, .restore_checked = true };
        self.state.session = try matrix.auth.Session.init(gpa, .{
            .base_url = try self.script.server.baseUrl(&url),
            .scheme_policy = session_mod.scheme_policy,
            .user_id = alice,
            .device_id = "A",
            .access_token = "tok-A",
        });
        self.state.session_verified = true;
        self.state.workspace.notifications.adapter = self.fake.notify();
        self.state.workspace.setup.banner_dismissed = true;
        try self.tester.init(std.testing.allocator, .init(&self.state, State.view), .{ .width = 1100, .height = 760 });
    }

    fn deinit(self: *App) void {
        self.tester.deinit();
        self.state.deinit();
        self.fake.deinit();
        self.script.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn step(self: *App) !void {
        self.tester.settle(0.05);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }

    fn waitText(self: *App, wanted: Text) !void {
        for (0..4000) |_| {
            try self.step();
            if (self.tester.hasText(wanted)) return;
        }
        return error.Timeout;
    }

    fn click(self: *App, label: Text) !void {
        try self.waitText(label);
        try self.tester.clickText(label);
        try self.step();
    }
};

/// Chooses it for the first room that has the mode `from`, with the list of the settings.
fn chooseMode(app: *App, comptime from: Text, mode: Text) !void {
    const t = &app.tester;
    try app.waitText(from);
    const button = for (t.ctx.a11y_items.items) |item| {
        if (std.mem.endsWith(u8, item.label, ", " ++ from)) break t.ctx.rects.get(item.id).?;
    } else return error.NoRoom;
    t.click(button.x + 5, button.y + 5);
    try app.step();
    // The menu is the last with these texts.
    var last: ?ui.Rect = null;
    for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, mode)) {
        last = t.ctx.rects.get(item.id);
    };
    const rect = last orelse return error.NoMode;
    t.click(rect.x + 5, rect.y + 5);
    try app.step();
}

test "the room details change the mode of the room" {
    var app: App = undefined;
    try app.start(&.{initialBatch()});
    defer app.deinit();
    app.state.workspace.side_panel_open = true;
    try app.click("muted");
    try app.waitText("✓");
    try app.click("Mentions only");
    for (0..4000) |_| {
        try app.step();
        if (app.script.logged("DELETE /_matrix/client/v3/pushrules/global/override/%21muted") == 1) break;
    } else return error.Timeout;
    try std.testing.expectEqual(1, app.script.logged("PUT /_matrix/client/v3/pushrules/global/room/%21muted%3Amatrix.test {\"actions\":[]}"));
    try std.testing.expectEqual(1, app.script.logged("DELETE /_matrix/client/v3/pushrules/global/override/%21muted"));
}

test "the menu of a room in the list has its notification mode" {
    var app: App = undefined;
    try app.start(&.{initialBatch()});
    defer app.deinit();
    try app.waitText("muted");
    const row = app.tester.findText("muted").?;
    app.tester.secondaryClick(row.x + 4, row.y + 4);
    try app.step();
    try app.click("Notifications");
    for ([_]Text{ "As in the account", "All messages", "Mentions only", "Muted" }) |mode| try std.testing.expect(app.tester.hasText(mode));
}

test "the open room of a focused window notifies nothing, and a background window does not read" {
    var app: App = undefined;
    try app.start(&.{ initialBatch(), joined(room("plain", said("a", "while you were away"))) });
    defer app.deinit();
    try app.click("plain");
    try app.waitText("history");
    // The receipt of this first read must not arrive after the window goes to the background.
    for (0..4000) |_| {
        try app.step();
        if (app.script.logged("/read_markers") > 0) break;
    } else return error.Timeout;
    for (0..30) |_| try app.step();
    try std.testing.expectEqual(0, app.fake.shown.items.len);
    const read_while_focused = app.script.logged("/read_markers");
    try std.testing.expect(read_while_focused > 0);

    // The next sync delivers a message while the window is in the background.
    app.tester.ctx.input.window_active = false;
    app.script.released.store(2, .release);
    for (0..4000) |_| {
        try app.step();
        if (app.fake.shown.items.len > 0 and app.tester.hasText("while you were away")) break;
    } else return error.Timeout;
    for (0..30) |_| try app.step();
    try std.testing.expectEqual(1, app.fake.shown.items.len);
    try std.testing.expectEqual(read_while_focused, app.script.logged("/read_markers"));

    // Looking at it again closes the notification and reads the room.
    app.tester.ctx.input.window_active = true;
    for (0..4000) |_| {
        try app.step();
        if (app.fake.closed.items.len == 1 and app.script.logged("/read_markers") > read_while_focused) break;
    } else return error.Timeout;
    try std.testing.expectEqual(1, app.fake.closed.items.len);
    try std.testing.expect(app.script.logged("/read_markers") > read_while_focused);
}

inline fn news(comptime rooms: []const Text) Text {
    comptime var events: Text = "";
    inline for (rooms, 0..) |name, index| events = events ++ (if (index == 0) "" else ",") ++ room(name, said("new" ++ name, "news of " ++ name));
    return joined(events);
}

/// Waits until `count` notifications were shown and all calls returned.
fn waitShown(app: *App, count: usize) !void {
    for (0..4000) |_| {
        try app.step();
        if (app.fake.shown.items.len == count and !app.state.workspace.notifications.isBusy()) return;
    }
    return error.Timeout;
}

test "clicking a notification opens its room, whatever is open, and waits for a dialog" {
    var app: App = undefined;
    try app.start(&.{ initialBatch(), news(&.{"other"}), news(&.{"fourth"}), news(&.{"plain"}) });
    defer app.deinit();
    const workspace = &app.state.workspace;
    try app.click("plain");
    try app.waitText("history");
    app.tester.ctx.input.window_active = false;
    app.script.released.store(2, .release);
    try waitShown(&app, 1);
    try std.testing.expectEqualStrings("!plain:matrix.test", workspace.selected.?);

    app.fake.activate(1);
    try app.waitText("news of other");
    try std.testing.expectEqualStrings("!other:matrix.test", workspace.selected.?);
    // The callback that raises the window did not run in this test.
    try std.testing.expect(workspace.notifications.wants_window);
    try std.testing.expectEqual(true, workspace.notifications.takeWindowWish(io));
    try std.testing.expect(!workspace.notifications.wants_window);

    // From another page with the quick switcher open.
    app.script.released.store(3, .release);
    try waitShown(&app, 2);
    workspace.main_view = .home;
    workspace.quick_switcher_open = true;
    app.fake.activate(app.fake.shown.items[1].id);
    try app.waitText("news of fourth");
    try std.testing.expectEqual(.timeline, workspace.main_view);
    try std.testing.expect(!workspace.quick_switcher_open);

    // A dialog may hold something that was typed.
    app.script.released.store(4, .release);
    try waitShown(&app, 3);
    workspace.settings.is_open = true;
    app.fake.activate(app.fake.shown.items[2].id);
    for (0..20) |_| try app.step();
    try std.testing.expect(workspace.settings.is_open);
    try std.testing.expectEqualStrings("!fourth:matrix.test", workspace.selected.?);
    workspace.settings.is_open = false;
    try app.waitText("news of plain");
    try std.testing.expectEqualStrings("!plain:matrix.test", workspace.selected.?);
}

test "a click leads into no room that was left, and after signing out nowhere" {
    var app: App = undefined;
    try app.start(&.{ initialBatch(), news(&.{ "other", "fourth" }), "\"rooms\":{\"leave\":{\"!other:matrix.test\":{}}}" });
    defer app.deinit();
    const workspace = &app.state.workspace;
    try app.click("plain");
    try app.waitText("history");
    app.tester.ctx.input.window_active = false;
    app.script.released.store(2, .release);
    try waitShown(&app, 2);
    app.script.released.store(3, .release);
    for (0..4000) |_| {
        try app.step();
        if (!app.tester.hasText("other")) break;
    } else return error.Timeout;
    try std.testing.expect(!app.tester.hasText("other"));
    app.fake.activate(1);
    for (0..20) |_| try app.step();
    try std.testing.expectEqualStrings("!plain:matrix.test", workspace.selected.?);
    try std.testing.expectEqual(null, workspace.notifications.target);

    workspace.notifications.wants_window = false;
    app.fake.activate(2);
    workspace.resetSession(io, &app.tester.ctx);
    app.fake.activate(2);
    for (0..4000) |_| {
        workspace.notifications.pump(io, null);
        if (!workspace.notifications.isBusy()) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    try std.testing.expect(workspace.notifications.target == null and !workspace.notifications.wants_window);
}

test "clicking the summary of many rooms opens the notifications page" {
    var app: App = undefined;
    try app.start(&.{ initialBatch(), news(&.{ "plain", "other", "fourth", "newer" }) });
    defer app.deinit();
    const workspace = &app.state.workspace;
    try app.click("plain");
    try app.waitText("history");
    app.tester.ctx.input.window_active = false;
    app.script.released.store(2, .release);
    try waitShown(&app, 1);
    try std.testing.expectEqualStrings("Zatrix", app.fake.shown.items[0].summary);
    app.fake.activate(1);
    for (0..4000) |_| {
        try app.step();
        if (workspace.main_view == .notifications) break;
    } else return error.Timeout;
    try std.testing.expectEqual(.notifications, workspace.main_view);
    try std.testing.expect(workspace.notifications.wants_window);
}

test "what the user chose about notifications lasts until the next start" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    {
        var state: State = .{ .io = io, .preview = true, .data_root = root };
        defer state.deinit();
        state.workspace.settings.choose(state.preferences.load(io, root).app);
        const settings = &state.workspace.settings;
        try std.testing.expect(settings.desktop_notifications and settings.notification_sounds and settings.notification_mode == 0);
        settings.desktop_notifications = false;
        settings.notification_sounds = false;
        settings.notification_mode = 2;
    }
    var next: Preferences = .{};
    const kept = next.load(io, root).app;
    try std.testing.expect(!kept.desktop_notifications and !kept.notification_sounds);
    try std.testing.expectEqual(2, kept.notification_mode);
}

test "the notifications view follows the counts of the server and says when nothing is new" {
    var app: App = undefined;
    try app.start(&.{ initialBatch(), joined("\"!other:matrix.test\":{\"unread_notifications\":{\"highlight_count\":1,\"notification_count\":2},\"timeline\":{\"events\":[" ++ said("new", "a body that stays in its room") ++ "]}}") });
    defer app.deinit();
    try app.waitText("other");
    const bell = for (app.tester.ctx.a11y_items.items) |item| {
        if (std.mem.eql(u8, item.label, "Notifications")) break app.tester.ctx.rects.get(item.id).?;
    } else return error.MissingButton;
    app.tester.click(bell.x + 18, bell.y + 18);
    try app.waitText("You're all caught up");

    app.script.released.store(2, .release);
    // Beside it in the list, and as an entry.
    for (0..4000) |_| {
        try app.step();
        if (!app.tester.hasText("You're all caught up")) break;
    } else return error.Timeout;
    var entries: usize = 0;
    for (app.tester.ctx.nodes.items) |n| if (n.content == .text and n.rect.x > 330) {
        entries += @intFromBool(std.mem.eql(u8, n.content.text.str, "other"));
        try std.testing.expect(std.mem.find(u8, n.content.text.str, "a body") == null);
    };
    try std.testing.expectEqual(1, entries);
    try std.testing.expect(app.tester.hasText("@ 2"));
}

test "the notifications empty state is centered in the pane with centered wrapped copy" {
    const design = @import("design.zig");
    const NotificationsPage = @import("ui/NotificationsPage.zig");
    const Invites = @import("ui/Invites.zig");
    const Scene = struct {
        invites: Invites = .{},
        avatars: @import("ui/Avatars.zig") = .{},
        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).row().sizeFull();
            defer root.end();
            _ = NotificationsPage.view(c, design.presets[0], .{
                .rooms = &.{},
                .invites = &.{},
                .answers = &self.invites,
                .loading = false,
                .failed = false,
                .avatars = &self.avatars,
            });
        }
    };
    var scene: Scene = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 1000, .height = 600 });
    defer tester.deinit();
    tester.settle(0.1);

    var found_heading = false;
    var found_detail = false;
    for (tester.ctx.nodes.items) |n| {
        if (n.content != .text) continue;
        const tx = n.content.text;
        if (std.mem.eql(u8, tx.str, "You're all caught up")) {
            found_heading = true;
            try std.testing.expectEqual(ui.TextAlign.center, tx.style.text_align);
            try std.testing.expect(@abs((n.rect.x + n.rect.w / 2) - 500) < 2);
        } else if (std.mem.eql(u8, tx.str, "New messages, mentions and invites show here.")) {
            found_detail = true;
            try std.testing.expectEqual(ui.TextAlign.center, tx.style.text_align);
            try std.testing.expect(@abs((n.rect.x + n.rect.w / 2) - 500) < 2);
        }
    }
    try std.testing.expect(found_heading and found_detail);
}

test "a refused notification mode is reported where it was chosen, and nowhere else" {
    var app: App = undefined;
    try app.start(&.{initialBatch()});
    defer app.deinit();
    app.script.refuse.store(true, .release);
    const ws = &app.state.workspace;
    ws.settings.is_open = true;
    ws.settings.tab = .notifications;
    try chooseMode(&app, "Muted", "All messages");
    try app.waitText("Action failed: not allowed");
    ws.settings.is_open = false;
    for (0..5) |_| try app.step();
    try std.testing.expect(!app.tester.hasText("Action failed: not allowed"));

    // From a room, also once its panel is closed and in the narrow layout.
    ws.side_panel_open = true;
    try app.click("muted");
    try app.waitText("✓");
    try app.click("Mentions only");
    ws.side_panel_open = false;
    ws.show_room = true;
    app.tester.resize(375, 700);
    try app.waitText("Action failed: not allowed");
    // It was seen, so the way back to the room list forgets it.
    try app.click("Rooms");
    for (0..3) |_| try app.step();
    ws.show_room = true;
    for (0..3) |_| try app.step();
    try std.testing.expect(!app.tester.hasText("Action failed: not allowed"));
}

test "the notifications view does not wait for rooms that the storage cannot give" {
    var app: App = undefined;
    try app.start(&.{});
    defer app.deinit();
    // A file where the directory should be, so that opening the storage fails.
    try app.tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    const root = try std.fs.path.joinZ(gpa, &.{ app.root, "file" });
    defer gpa.free(root);
    app.state.data_root = root;
    defer app.state.data_root = app.root;
    app.state.workspace.main_view = .notifications;
    try app.waitText("The rooms could not be loaded");
    try std.testing.expect(!app.tester.hasText("Loading rooms…") and !app.tester.hasText("You're all caught up"));
    // Nor does Home.
    app.state.workspace.main_view = .home;
    app.tester.ctx.changed = true;
    try app.waitText("The rooms could not be loaded");
    try std.testing.expect(!app.tester.hasText("Loading rooms…"));
}

test "notification settings warn about full content and say when the system has none" {
    var fake: Notify.Fake = .{};
    defer fake.deinit();
    var state: State = .{ .io = io, .preview = true };
    defer state.deinit();
    state.workspace.settings.is_open = true;
    state.workspace.settings.tab = .notifications;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Not available on this system yet"));
    try std.testing.expect(!tester.hasText("Desktop notifications"));

    state.workspace.notifications.adapter = fake.notify();
    tester.settle(0.2);
    try std.testing.expect(!tester.hasText("Not available on this system yet"));
    try std.testing.expect(!tester.hasText("Unread badge counters"));
    try std.testing.expectEqual(0, state.workspace.settings.notification_mode);
    try std.testing.expect(!tester.hasText("The system may store notification text, including text of encrypted messages."));
    try tester.clickText("Show message preview");
    tester.settle(0.2);
    try std.testing.expectEqual(2, state.workspace.settings.notification_mode);
    try std.testing.expect(tester.hasText("The system may store notification text, including text of encrypted messages."));
    try tester.clickText("Desktop notifications");
    tester.settle(0.2);
    try std.testing.expect(!state.workspace.settings.desktop_notifications);
}

test "notification settings show live privacy preview and per-room mode overrides" {
    var fake: Notify.Fake = .{};
    defer fake.deinit();
    var state: State = .{ .io = io, .preview = true };
    defer state.deinit();
    state.workspace.notifications.adapter = fake.notify();
    state.workspace.settings.is_open = true;
    state.workspace.settings.tab = .notifications;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);

    try std.testing.expect(tester.hasText("Live preview"));
    try std.testing.expect(tester.hasText("New message"));

    try tester.clickText("Show sender name");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Morgan (Design)"));

    try tester.clickText("Show message preview");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("The new plan is ready."));
    // Without the sender there is no text either.
    try tester.clickText("Show sender name");
    tester.settle(0.2);
    try std.testing.expectEqual(0, state.workspace.settings.notification_mode);
}

test "settings change the mode of a room even where the system shows no notifications" {
    var app: App = undefined;
    try app.start(&.{initialBatch()});
    defer app.deinit();
    app.state.workspace.notifications.adapter = .unavailable;
    app.state.workspace.settings.is_open = true;
    app.state.workspace.settings.tab = .notifications;
    try app.waitText("Rooms");
    try std.testing.expect(app.tester.hasText("Not available on this system yet"));
    // No room of the batch has this mode yet.
    try chooseMode(&app, "Muted", "All messages");
    for (0..4000) |_| {
        try app.step();
        if (app.script.logged("PUT /_matrix/client/v3/pushrules/global/room/") > 0) break;
    } else return error.Timeout;
    try std.testing.expect(app.script.logged("PUT /_matrix/client/v3/pushrules/global/room/") > 0);
}

test "who can join loads late and does not move the notification modes" {
    var app: App = undefined;
    try app.start(&.{initialBatch()});
    defer app.deinit();
    app.state.workspace.side_panel_open = true;
    try app.click("muted");
    try app.waitText("✓");
    const labels = [_]Text{ "Mentions only", "Members and access", "Media and files", "Leave room" };
    var before: [labels.len]f32 = undefined;
    for (labels, &before) |label, *y| y.* = app.tester.findText(label).?.y;
    // It is there once the worker checked the permissions.
    try app.waitText("Unknown");
    for (labels, before) |label, y| try std.testing.expectEqual(y, app.tester.findText(label).?.y);
}

test "a notice goes to the system in the frame that takes it" {
    var app: App = undefined;
    try app.start(&.{initialBatch()});
    defer app.deinit();
    try app.waitText("plain");
    for (0..30) |_| try app.step();
    // A window that nobody looks at may draw no other frame until the next sync.
    app.tester.ctx.input.window_active = false;
    const workspace = &app.state.workspace;
    try workspace.worker.notices.append(session_mod.zeroing_gpa, try testNotice("!plain:matrix.test", 1, false));
    app.tester.frame();
    try std.testing.expect(workspace.notifications.running != null);
}

test "a notification waits for the picture of its sender, and a generic one asks for none" {
    var desk: Desk = .{ .settings = .{ .notification_mode = 2 } };
    defer desk.deinit();
    var avatars: Avatars = .{};
    defer avatars.deinit();
    desk.notifications.adapter = desk.fake.notify();
    const url = "mxc://matrix.test/morgan";
    var notice = try testNotice("!a:x", 1, false);
    notice.avatar = try session_mod.zeroing_gpa.dupe(u8, url);
    var list: Notices.List = .empty;
    try list.append(session_mod.zeroing_gpa, notice);
    desk.notifications.receive(&list, &desk.settings, null);
    try avatars.loading.put(gpa, 1, {});
    desk.notifications.pump(io, &avatars);
    try std.testing.expect(desk.notifications.running == null and desk.notifications.isBusy());
    // Blue and opaque, then half of a red.
    try std.testing.expect(avatars.cache.putPixels("avatar:" ++ url, &.{ 255, 0, 0, 255, 0, 0, 64, 128 }, 2, 1));
    desk.notifications.pump(io, &avatars);
    try desk.deliver();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 127, 0, 0, 128 }, desk.fake.shown.items[0].picture.?);

    desk.settings.notification_mode = 0;
    notice = try testNotice("!a:x", 1, false);
    notice.avatar = try session_mod.zeroing_gpa.dupe(u8, url);
    list = .empty;
    try list.append(session_mod.zeroing_gpa, notice);
    desk.notifications.receive(&list, &desk.settings, null);
    desk.notifications.pump(io, &avatars);
    try desk.deliver();
    try std.testing.expectEqual(null, desk.fake.shown.items[1].picture);
}

test "a direct chat is not named twice" {
    var desk: Desk = .{ .settings = .{ .notification_mode = 2 } };
    defer desk.deinit();
    var notice = try testNotice("!a:x", 1, false);
    session_mod.zeroing_gpa.free(notice.room);
    notice.room = try session_mod.zeroing_gpa.dupe(u8, "Morgan");
    try desk.receive(&.{notice}, null);
    try std.testing.expectEqualStrings("Morgan", desk.fake.shown.items[0].summary);
    try std.testing.expectEqualStrings("the launch is on Friday", desk.fake.shown.items[0].body);
}
