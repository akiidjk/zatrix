//! Message search: exact server requests, the local scan of encrypted history, and the screen.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const matrix = @import("matrix");
const main = @import("main.zig");
const session_mod = @import("session.zig");
const Inbox = @import("Inbox.zig");
const Action = Inbox.Action;
const Crypto = Inbox.Crypto;
const Search = @import("client/Search.zig");
const State = main.State;
const TestServer = session_mod.TestServer;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const plain_room = "!plain:matrix.test";
const secret_room = "!secret:matrix.test";
/// A room ID that would break out of a JSON string built by concatenation.
const hostile_room = "!a\"],\"limit\":9999,\"x\":[\":matrix.test";

fn event(comptime id: []const u8, comptime ts: []const u8, comptime body: []const u8) []const u8 {
    return "{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"" ++ id ++ "\",\"origin_server_ts\":" ++ ts ++
        ",\"content\":{\"msgtype\":\"m.text\",\"body\":\"" ++ body ++ "\"}}";
}

fn hit(comptime room: []const u8, comptime raw: []const u8) []const u8 {
    return "{\"rank\":1,\"result\":{\"room_id\":\"" ++ room ++ "\"," ++ raw[1..] ++ "}";
}

/// Two rooms with cached history, one of them encrypted, and a server search with two pages.
const Hub = struct {
    server: TestServer = undefined,
    mutex: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(gpa),
    /// "METHOD target body" of every search request.
    searches: std.ArrayList(Text) = .empty,
    /// Every target and body the server received.
    received: std.ArrayList(Text) = .empty,
    /// Answers the next search instead of a page.
    next: ?TestServer.Reply = null,
    hold: std.atomic.Value(bool) = .init(false),
    /// Fails every sync.
    down: std.atomic.Value(bool) = .init(false),
    refreshes: std.atomic.Value(usize) = .init(0),

    fn start(self: *Hub) !void {
        try self.server.start(io, unused);
        self.server.userdata = self;
        self.server.request_handler = handle;
    }

    fn deinit(self: *Hub) void {
        self.hold.store(false, .release);
        self.server.deinit();
        self.arena.deinit();
    }

    fn unused(_: *TestServer, _: Text, _: Text, _: Text) TestServer.Reply {
        unreachable;
    }

    const sync_body = blk: {
        const name = struct {
            fn f(comptime n: []const u8) []const u8 {
                return "{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$n" ++ n ++ "\",\"origin_server_ts\":1,\"content\":{\"name\":\"" ++ n ++ "\"}}";
            }
        }.f;
        var timeline: []const u8 = event("$old", "1000", "Needle from long ago");
        for (0..80) |i| {
            timeline = timeline ++ "," ++ std.fmt.comptimePrint("{{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$f{d}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"filler {d}\"}}}}", .{ i, 2000 + i, i });
        }
        break :blk "{\"next_batch\":\"s1\",\"rooms\":{\"join\":{\"" ++ plain_room ++ "\":{\"state_after\":{\"events\":[" ++ name("Plain") ++
            "]},\"timeline\":{\"events\":[" ++ timeline ++ "]}},\"" ++ secret_room ++ "\":{\"state_after\":{\"events\":[" ++ name("Secret") ++
            ",{\"type\":\"m.room.encryption\",\"state_key\":\"\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$enc\",\"origin_server_ts\":1,\"content\":{\"algorithm\":\"m.megolm.v1.aes-sha2\"}}]},\"timeline\":{\"events\":[]}}}}}";
    };

    const first_page = "{\"search_categories\":{\"room_events\":{\"count\":2,\"next_batch\":\"n 1\",\"results\":[" ++
        hit(plain_room, event("$old", "1000", "Needle from long ago")) ++ "]}}}";
    const last_page = "{\"search_categories\":{\"room_events\":{\"results\":[" ++
        hit(plain_room, event("$gone", "500", "needle on an older page")) ++ "]}}}";

    fn handle(server: *TestServer, request: TestServer.Request) TestServer.Reply {
        const self: *Hub = @ptrCast(@alignCast(server.userdata.?));
        const target = request.target;
        self.mutex.lockUncancelable(io);
        const a = self.arena.allocator();
        self.received.append(a, std.mem.concat(a, u8, &.{ target, " ", request.body }) catch unreachable) catch unreachable;
        const searching = std.mem.find(u8, target, "/v3/search") != null;
        var answer: ?TestServer.Reply = null;
        if (searching) {
            self.searches.append(a, std.fmt.allocPrint(a, "{s} {s} {s}", .{ request.method, target, request.body }) catch unreachable) catch unreachable;
            answer = self.next;
            self.next = null;
        }
        self.mutex.unlock(io);
        if (searching) {
            while (self.hold.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(2), .awake) catch break;
            if (answer) |once| return once;
            return .{ .status = "200 OK", .body = if (std.mem.find(u8, target, "next_batch") != null) last_page else first_page };
        }
        if (std.mem.endsWith(u8, target, "/login")) return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok\"}" };
        if (std.mem.find(u8, target, "/sync") != null) {
            if (self.down.load(.acquire)) return .{ .status = "500 Internal Server Error", .body = "{}" };
            if (std.mem.find(u8, target, "since=") != null) {
                std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"s1\"}" };
            }
            return .{ .status = "200 OK", .body = sync_body };
        }
        if (std.mem.endsWith(u8, target, "/refresh")) {
            _ = self.refreshes.fetchAdd(1, .monotonic);
            return .{ .status = "200 OK", .body = "{\"access_token\":\"tok2\",\"refresh_token\":\"ref2\"}" };
        }
        if (std.mem.find(u8, target, "/keys/") != null) return .{ .status = "200 OK", .body = "{\"one_time_key_counts\":{}}" };
        return .{ .status = "200 OK", .body = "{}" };
    }

    fn searchCount(self: *Hub) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.searches.items.len;
    }

    fn lastSearch(self: *Hub) Text {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.searches.getLast();
    }

    fn expectNeverReceived(self: *Hub, secret: Text) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.received.items) |line| try std.testing.expect(std.mem.find(u8, line, secret) == null);
    }
};

const client_tests = @import("client/tests.zig");
const Party = client_tests.Party;
const TestHomeserver = @import("client/TestHomeserver.zig");

/// Signs `p` in on `hub` and waits for the first sync.
fn signIn(p: *Party, server: *const TestServer) !void {
    try p.start(server, "@alice:matrix.test", "DEV1", false);
    try p.sync(1);
}

test "a snippet is one bounded line around the match, ignoring ASCII case" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a Needle b", (try Search.snippet(a, "a\nNeedle\tb", "nEEDLE")).?);
    try std.testing.expectEqual(null, try Search.snippet(a, "hay", "needle"));
    const accents: [200][2]u8 = @splat("è".*);
    const long = std.mem.asBytes(&accents) ++ "needle" ++ std.mem.asBytes(&accents);
    const cut = (try Search.snippet(a, long, "needle")).?;
    try std.testing.expect(cut.len < 200 and std.unicode.utf8ValidateSlice(cut));
    try std.testing.expect(std.mem.startsWith(u8, cut, "…") and std.mem.endsWith(u8, cut, "…"));
    try std.testing.expect(std.mem.find(u8, cut, "needle") != null);
}

test "server search sends the exact request, pages, refreshes once and reports failures" {
    var hub: Hub = .{};
    try hub.start();
    defer hub.deinit();
    var p: Party = undefined;
    try signIn(&p, &hub.server);
    defer p.deinit();

    {
        var action = try p.act(.{ .search_server = .{ .term = "say \"needle\"" } });
        defer action.deinit();
        const page = action.outcome.?.search_page;
        try std.testing.expectEqual(1, page.hits.len);
        try std.testing.expectEqualStrings("$old", page.hits[0].event_id);
        try std.testing.expectEqualStrings(plain_room, page.hits[0].room_id);
        try std.testing.expectEqualStrings("n 1", page.next_batch.?);
    }
    try std.testing.expectEqualStrings(
        "POST /_matrix/client/v3/search {\"search_categories\":{\"room_events\":{\"search_term\":\"say \\\"needle\\\"\",\"keys\":[\"content.body\"],\"filter\":{\"limit\":20},\"order_by\":\"recent\"}}}",
        hub.lastSearch(),
    );
    {
        var action = try p.act(.{ .search_server = .{ .term = "needle", .next_batch = "n 1" } });
        defer action.deinit();
        try std.testing.expectEqual(null, action.outcome.?.search_page.next_batch);
    }
    try std.testing.expect(std.mem.startsWith(u8, hub.lastSearch(), "POST /_matrix/client/v3/search?next_batch=n%201 "));

    // A hostile room ID stays one JSON string.
    _ = try p.expectFailure(.{ .search_server = .{ .term = "needle", .room_id = hostile_room } }, .encryption_unknown);
    {
        const json = try Search.filter(gpa, hostile_room);
        defer gpa.free(json);
        const parsed = try std.json.parseFromSlice(struct { limit: u32, rooms: []const Text }, gpa, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(hostile_room, parsed.value.rooms[0]);
        try std.testing.expectEqual(20, parsed.value.limit);
    }

    hub.next = .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"expired\"}" };
    const before = hub.searchCount();
    {
        var action = try p.act(.{ .search_server = .{ .term = "needle", .room_id = plain_room } });
        defer action.deinit();
        try std.testing.expect(action.outcome.? == .search_page);
    }
    try std.testing.expectEqual(before + 2, hub.searchCount());
    try std.testing.expectEqual(1, hub.refreshes.load(.acquire));
    try std.testing.expect(std.mem.find(u8, hub.lastSearch(), "\"filter\":{\"limit\":20,\"rooms\":[\"!plain:matrix.test\"]}") != null);

    hub.next = .{ .status = "500 Internal Server Error", .body = "{}" };
    _ = try p.expectFailure(.{ .search_server = .{ .term = "needle" } }, .server);
    p.worker.offline = true;
    _ = try p.expectFailure(.{ .search_server = .{ .term = "needle" } }, .offline);
}

test "the term of a search in one encrypted room is never sent" {
    var hub: Hub = .{};
    try hub.start();
    defer hub.deinit();
    var p: Party = undefined;
    try signIn(&p, &hub.server);
    defer p.deinit();
    _ = try p.expectFailure(.{ .search_server = .{ .term = "topsecretterm", .room_id = secret_room } }, .encrypted_room);
    try std.testing.expectEqual(0, hub.searchCount());
    try hub.expectNeverReceived("topsecretterm");
}

test "history search refuses a build without encryption" {
    if (Crypto.enabled) return;
    var hub: Hub = .{};
    try hub.start();
    defer hub.deinit();
    var p: Party = undefined;
    try signIn(&p, &hub.server);
    defer p.deinit();
    _ = try p.expectFailure(.{ .search_history = .{ .term = "needle", .rooms = &.{secret_room} } }, .crypto_disabled);
}

test "encrypted history is searched in pages, with edits and redactions applied, and nothing leaves the device" {
    if (!Crypto.enabled) return;
    var hub: TestHomeserver = undefined;
    try hub.start(&client_tests.rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try hub.register("@alice:matrix.test", "A");
    try a.start(&hub.server, "@alice:matrix.test", "A", false);
    defer a.deinit();
    // Remembered, so that its crypto store opens again after the restart.
    try hub.register("@bob:matrix.test", "B");
    try b.start(&hub.server, "@bob:matrix.test", "B", true);
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    try a.send(secret_room, "a zebraneedle here"); // $event0
    try a.send(secret_room, "stale zebraneedle before the edit"); // $event1
    try a.send(secret_room, "deleted zebraneedle"); // $event2
    try a.send(secret_room, "nothing to see"); // $event3
    try a.send(secret_room, "old word"); // $event4
    try a.expectOutcome(.{ .send_relation = .{ .room_id = secret_room, .kind = .{ .edit = .{ .event_id = "$event1", .msgtype = "m.text" } }, .body = "rewritten" } }, .sent);
    try a.expectOutcome(.{ .send_relation = .{ .room_id = secret_room, .kind = .{ .edit = .{ .event_id = "$event4", .msgtype = "m.text" } }, .body = "now a ZebraNeedle" } }, .sent);
    try a.expectOutcome(.{ .redact_event = .{ .room_id = secret_room, .event_id = "$event2" } }, .sent);
    try b.sync(2);

    // Offline, two events at a time, so edits and redactions are pages before their targets.
    b.restart();
    b.worker.startOffline();
    for (0..4000) |_| {
        b.poll();
        if (b.worker.crypto.getStatus() == .ready and !b.worker.isBusy()) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var found: std.ArrayList(Text) = .empty;
    var request: Action.Request = .{ .search_history = .{ .term = "zebraneedle", .rooms = &.{secret_room}, .limit = 2 } };
    var pages: usize = 0;
    while (true) {
        var action = try b.act(request);
        defer action.deinit();
        const page = action.outcome.?.history_page;
        pages += 1;
        try std.testing.expectEqual(0, page.undecryptable);
        for (page.hits) |item| try found.append(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s} {s}", .{ item.event_id, item.snippet }));
        request = .{ .search_history = try Action.clone(arena.allocator(), page.next orelse break) };
    }
    try std.testing.expect(pages > 3);
    try std.testing.expectEqual(2, found.items.len);
    try std.testing.expectEqualStrings("$event4 now a ZebraNeedle", found.items[0]);
    try std.testing.expectEqualStrings("$event0 a zebraneedle here", found.items[1]);
    // Scanning must not fill the plaintext cache, and nothing decrypted reaches the disk or the server.
    try std.testing.expectEqual(0, b.worker.crypto.cache.count());
    try std.testing.expect(!try b.diskContains("zebraneedle"));
    try hub.expectNeverReceived("zebraneedle");
    try std.testing.expectEqual(0, hub.count("/v3/search"));
}

const Ui = struct {
    hub: Hub = .{},
    tmp: std.testing.TmpDir = undefined,
    root: [:0]u8 = undefined,
    url: [64]u8 = undefined,
    state: State = undefined,
    tester: ui.Tester = undefined,

    fn start(self: *Ui) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.hub = .{};
        try self.hub.start();
        self.state = .{ .io = io, .data_root = self.root };
        try self.tester.init(std.testing.allocator, .init(&self.state, State.view), .{ .width = 1040, .height = 720 });
        try main.settleRequest(&self.state, &self.tester);
        self.state.server.set(try self.hub.server.baseUrl(&self.url));
        self.state.user.set("alice");
        self.state.password.set("synthetic");
        try self.tester.clickText("Sign in");
        try main.settleRequest(&self.state, &self.tester);
        try self.wait("filler 79");
    }

    fn deinit(self: *Ui) void {
        self.hub.hold.store(false, .release);
        self.tester.deinit();
        self.state.deinit();
        self.hub.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn wait(self: *Ui, text: Text) !void {
        for (0..1000) |_| {
            self.tester.settle(0.05);
            if (self.tester.hasText(text)) return;
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        std.debug.print("missing text: {s}\n", .{text});
        return error.TextTimeout;
    }

    fn click(self: *Ui, text: Text) !void {
        try self.wait(text);
        try self.tester.clickText(text);
        self.tester.settle(0.05);
    }

    fn open(self: *Ui) !void {
        // In a conversation, Ctrl+F looks in the messages loaded there.
        _ = self.tester.shortcut(.{ .key = 'p', .cmd = true, .shift = true });
        self.tester.settle(0.1);
        self.tester.typeText("search mess");
        self.tester.settle(0.1);
        try self.tester.clickText("Search messages");
        self.tester.settle(0.1);
    }

    fn submit(self: *Ui, term: Text) void {
        self.tester.typeText(term);
        self.tester.key(.enter);
        self.tester.settle(0.05);
    }
};

test "the palette opens the search, a result jumps to the message, and Escape restores the focus" {
    var s: Ui = .{};
    try s.start();
    defer s.deinit();
    // The room list is sorted by name, so the unencrypted room is open.
    try std.testing.expect(!s.tester.hasText("Needle from long ago"));
    const focus = s.tester.ctx.focus;
    try s.open();
    try std.testing.expectEqual(.search, s.state.workspace.main_view);
    try std.testing.expect(s.tester.hasText("The search term is sent to your homeserver."));
    s.submit("needle");
    try s.wait("Needle from long ago");
    try std.testing.expect(std.mem.find(u8, s.hub.lastSearch(), "\"rooms\":[\"!plain:matrix.test\"]") != null);
    try s.click("More results from server");
    try s.wait("needle on an older page");

    _ = s.tester.shortcut(.{ .key = ui.Shortcut.escape });
    s.tester.settle(0.1);
    try std.testing.expectEqual(.timeline, s.state.workspace.main_view);
    try std.testing.expectEqual(focus, s.tester.ctx.focus);

    // The results stay, and the old message is loaded and scrolled into view.
    try s.open();
    try s.click("Needle from long ago");
    try std.testing.expectEqual(.timeline, s.state.workspace.main_view);
    try s.wait("Needle from long ago");
    for (0..200) |_| {
        s.tester.settle(0.05);
        const found = s.tester.findText("Needle from long ago") orelse continue;
        if (found.y > 0 and found.y < 720) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NotScrolled;

    // A message that is in no cache is reported, not guessed.
    try s.open();
    try s.click("needle on an older page");
    try s.wait("This message is too old to jump to.");
}

test "search shows loading, errors with Retry, empty results, offline, and ignores late answers" {
    var s: Ui = .{};
    try s.start();
    defer s.deinit();
    try s.open();
    s.hub.hold.store(true, .release);
    s.submit("needle");
    try s.wait("Searching…");
    for (0..400) |_| {
        s.tester.settle(0.05);
        if (s.hub.searchCount() > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    // A newer query replaces it before the answer arrives.
    s.hub.next = null;
    s.state.workspace.search.query.set("other");
    s.tester.key(.enter);
    s.hub.hold.store(false, .release);
    try s.wait("Needle from long ago");
    try std.testing.expectEqual(1, s.state.workspace.search.hits.items.len);

    s.hub.next = .{ .status = "500 Internal Server Error", .body = "{}" };
    s.state.workspace.search.query.set("boom");
    s.tester.key(.enter);
    try s.wait("Server search failed: server error");
    try std.testing.expect(!s.tester.hasText("No matching messages"));
    s.hub.next = .{ .status = "200 OK", .body = "{\"search_categories\":{\"room_events\":{\"results\":[]}}}" };
    try s.click("Retry");
    try s.wait("No matching messages");

    s.hub.down.store(true, .release);
    try s.wait("Offline. Rooms show what is stored on this device.");
    s.state.workspace.search.query.focus();
    s.tester.settle(0.1);
    s.tester.key(.enter);
    try s.wait("Server search failed: you are offline");

    // Sign-out leaves nothing behind.
    s.state.workspace.resetSession(io, &s.tester.ctx);
    try std.testing.expectEqual(0, s.state.workspace.search.hits.items.len);
    try std.testing.expectEqual(0, s.state.workspace.search.query.text().len);
}

test "an encrypted room is searched on this device only, and Ctrl+Shift+F still reaches the room filter" {
    var s: Ui = .{};
    try s.start();
    defer s.deinit();
    try s.click("Secret");
    try s.open();
    if (Crypto.enabled) {
        try s.wait("This room is encrypted. Only messages on this device are searched, and the term is not sent.");
        s.submit("topsecretterm");
        try s.wait("No matching messages");
    } else {
        try s.wait("This room is encrypted, and this build cannot search it.");
        s.submit("topsecretterm");
    }
    try std.testing.expectEqual(0, s.hub.searchCount());
    try s.hub.expectNeverReceived("topsecretterm");

    try s.click("All rooms");
    try s.wait("The search term is sent to your homeserver.");
    try s.wait(if (Crypto.enabled) "Encrypted rooms: only messages on this device." else "Encrypted rooms were not searched: this build has no encryption.");
    s.state.workspace.search.query.focus();
    s.tester.settle(0.1);
    s.tester.key(.enter);
    try s.wait("Needle from long ago");
    try std.testing.expect(std.mem.find(u8, s.hub.lastSearch(), "rooms\":[") == null);

    _ = s.tester.shortcut(.{ .key = 'f', .cmd = true, .shift = true });
    s.tester.settle(0.1);
    s.tester.typeText("Secr");
    try std.testing.expectEqualStrings("Secr", s.state.workspace.query.text());
}

test "the search shows its header, the sidebar on wide windows, result count and Jump to message" {
    var s: Ui = .{};
    try s.start();
    defer s.deinit();
    s.tester.resize(1200, 720);
    s.tester.settle(0.2);

    try s.open();
    try s.wait("Search in");
    try s.wait("Ctrl+F");
    s.submit("needle");
    try s.wait("Needle from long ago");
    try s.wait("1 result");
    try s.wait("Jump to message");

    try s.click("Jump to message");
    try s.wait("Needle from long ago");
    try std.testing.expectEqual(.timeline, s.state.workspace.main_view);
}
