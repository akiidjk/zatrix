//! Moderation and room settings against the loopback homeserver: the exact requests of the worker,
//! and the headless user flows of the side panel and the message menu.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const Action = Inbox.Action;
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";
const rooms_path = "/_matrix/client/v3/rooms/%21room%3Amatrix.test/";

fn startHub(hub: *TestHomeserver) !void {
    try hub.start(&.{
        .{ .id = room, .encrypted = false, .members = &.{ alice, bob, carol } },
        .{ .id = other, .encrypted = false, .members = &.{alice} },
    });
    try hub.register(alice, "A");
    try hub.setState(room, "m.room.member", bob, bob, "{\"membership\":\"join\",\"displayname\":\"Robert\"}");
}

/// Makes the room a version 11 room of `creator` with these power levels.
pub fn govern(hub: *TestHomeserver, creator: Text, levels: Text) !void {
    try hub.setState(room, "m.room.create", "", creator, "{\"room_version\":\"11\"}");
    try hub.setState(room, "m.room.power_levels", "", creator, levels);
    try hub.setState(room, "m.room.join_rules", "", creator, "{\"join_rule\":\"invite\"}");
}

const admin_levels = "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ carol ++ "\":25},\"users_default\":0,\"events\":{\"m.room.name\":50},\"org.example.big\":123456789012345678901234567890,\"org.example.note\":{\"keep\":[true,null]}}";

/// The body of the last request whose log line contains `part`.
pub fn lastBody(hub: *TestHomeserver, part: Text) !Text {
    hub.mutex.lockUncancelable(io);
    defer hub.mutex.unlock(io);
    var index = hub.log.items.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.find(u8, hub.log.items[index], part) != null) return hub.bodies.items[index];
    }
    return error.NoRequest;
}

/// A signed-in worker without a window.
pub const Party = struct {
    hub: TestHomeserver,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    keyring: SecretStore.Fake = .{},
    session: matrix.auth.Session,
    worker: Inbox.Worker = .{},

    pub fn start(self: *Party) !void {
        try startHub(&self.hub);
        var url: [64]u8 = undefined;
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        self.keyring = .{};
        self.worker = .{};
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.session = try matrix.auth.Session.init(gpa, .{
            .base_url = try self.hub.server.baseUrl(&url),
            .scheme_policy = session_mod.scheme_policy,
            .user_id = alice,
            .device_id = "A",
            .access_token = "tok-A",
            .refresh_token = "ref-A",
        });
    }

    pub fn deinit(self: *Party) void {
        self.worker.deinit(io);
        self.session.deinit(gpa);
        self.keyring.deinit();
        self.hub.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn poll(self: *Party) void {
        _ = self.worker.poll(io, self.root, &self.session, self.keyring.store(), false);
    }

    /// Waits until the synced power levels of the room contain `part`.
    pub fn synced(self: *Party, part: Text) !void {
        for (0..60_000) |_| {
            self.poll();
            if (self.worker.active_job == .sync_poll) if (self.worker.client) |*client| {
                // The running sync writes the store.
                client.store_mutex.lockUncancelable(io);
                defer client.store_mutex.unlock(io);
                if (client.store.rooms.getPtr(room)) |found| {
                    if (part.len == 0) return;
                    if (found.stateEvent("m.room.power_levels", "")) |raw| if (std.mem.find(u8, raw.bytes, part) != null) return;
                }
            };
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    pub fn finish(self: *Party, id: u64) !Action {
        for (0..60_000) |_| {
            self.poll();
            for (self.worker.completed_actions.items, 0..) |action, index| {
                if (action.id == id) return self.worker.completed_actions.orderedRemove(index);
            }
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    pub fn expect(self: *Party, request: Action.Request, kind: ?Action.Failure.Kind) !void {
        var action = try self.finish(self.worker.submit(request) orelse return error.Refused);
        defer action.deinit();
        const failed: ?Action.Failure.Kind = if (action.outcome.? == .failed) action.outcome.?.failed.kind else null;
        try std.testing.expectEqual(kind, failed);
    }
};

test "a role change reads the current power levels and alters only that entry" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try govern(&party.hub, alice, admin_levels);
    try party.synced(alice);

    try party.expect(.{ .set_role = .{ .room_id = room, .user_id = bob, .level = 50 } }, null);
    try std.testing.expectEqualStrings(
        "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ carol ++ "\":25,\"" ++ bob ++ "\":50},\"users_default\":0,\"events\":{\"m.room.name\":50},\"org.example.big\":123456789012345678901234567890,\"org.example.note\":{\"keep\":[true,null]}}",
        try lastBody(&party.hub, "PUT " ++ rooms_path ++ "state/m.room.power_levels"),
    );
    try std.testing.expectEqual(1, party.hub.count("GET " ++ rooms_path ++ "state/m.room.power_levels"));
    try std.testing.expectEqual(1, party.hub.count("PUT " ++ rooms_path ++ "state/m.room.power_levels"));

    // The default role removes the entry, and nothing else.
    try party.expect(.{ .set_role = .{ .room_id = room, .user_id = carol, .level = 25, .on = false } }, null);
    const body = try lastBody(&party.hub, "PUT ");
    try std.testing.expect(std.mem.find(u8, body, carol) == null);
    try std.testing.expect(std.mem.find(u8, body, "\"" ++ bob ++ "\":50") != null);
}

test "missing or malformed power levels refuse the role change and write nothing" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try party.hub.setState(room, "m.room.create", "", alice, "{\"room_version\":\"11\"}");
    try party.synced("");
    const request: Action.Request = .{ .set_role = .{ .room_id = room, .user_id = bob, .level = 100 } };

    try party.expect(request, .unusable_power_levels);
    try party.hub.setState(room, "m.room.power_levels", "", alice, "{\"users\":\"everyone\"}");
    try party.expect(request, .unusable_power_levels);
    try std.testing.expectEqual(0, party.hub.count("PUT "));
}

test "a lost answer is retried without a second change, and a role the account lacks is not sent" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try govern(&party.hub, alice, admin_levels);
    try party.synced(alice);
    const request: Action.Request = .{ .set_role = .{ .room_id = room, .user_id = bob, .level = 100 } };

    party.hub.fault = .{ .match = "PUT ", .status = "502 Bad Gateway", .after = true };
    try party.expect(request, .server);
    try party.expect(request, null);
    try std.testing.expectEqual(1, party.hub.count("PUT "));

    // Demoted elsewhere: the synced state no longer allows it.
    try party.hub.setState(room, "m.room.power_levels", "", alice, "{\"users\":{\"" ++ carol ++ "\":100}}");
    try party.synced(carol ++ "\":100");
    try party.expect(request, .forbidden);
    try std.testing.expectEqual(1, party.hub.count("PUT "));
}

test "kick, ban and unban send the user and reason, report 403 and refresh an expired token once" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try govern(&party.hub, alice, admin_levels);
    try party.synced(alice);
    const path = "POST " ++ rooms_path;

    try party.expect(.{ .kick_user = .{ .room_id = room, .user_id = bob, .reason = "spam" } }, null);
    try std.testing.expectEqualStrings("{\"user_id\":\"" ++ bob ++ "\",\"reason\":\"spam\"}", try lastBody(&party.hub, path ++ "kick"));
    party.hub.fault = .{ .match = "/ban", .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"synthetic\"}" };
    try party.expect(.{ .ban_user = .{ .room_id = room, .user_id = carol } }, null);
    try std.testing.expectEqualStrings("{\"user_id\":\"" ++ carol ++ "\"}", try lastBody(&party.hub, path ++ "ban"));
    try std.testing.expectEqual(2, party.hub.count(path ++ "ban"));
    try std.testing.expectEqual(1, party.hub.count("/refresh"));
    // Only the rejected request ran again.
    try std.testing.expectEqual(1, party.hub.count(path ++ "kick"));

    party.hub.fault = .{ .match = "/unban", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try party.expect(.{ .unban_user = .{ .room_id = room, .user_id = carol } }, .forbidden);
    try party.expect(.{ .unban_user = .{ .room_id = room, .user_id = carol } }, null);
    const long: [501]u8 = @splat('a');
    try party.expect(.{ .kick_user = .{ .room_id = room, .user_id = bob, .reason = &long } }, .invalid_request);
    try std.testing.expectEqual(1, party.hub.count(path ++ "kick"));
}

test "name, topic and join rule: one write each, and the topic keeps unknown fields" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try govern(&party.hub, alice, admin_levels);
    try party.hub.setState(room, "m.room.topic", "", bob, "{\"topic\":\"old\",\"m.topic\":{\"m.text\":[{\"body\":\"<b>old</b>\",\"mimetype\":\"text/html\"}],\"org.example.lang\":\"en\"},\"org.example.pinned\":true}");
    try party.synced(alice);
    const path = "PUT " ++ rooms_path ++ "state/";

    try party.expect(.{ .set_room_name = .{ .room_id = room, .name = "Lobby" } }, null);
    try std.testing.expectEqualStrings("{\"name\":\"Lobby\"}", try lastBody(&party.hub, path ++ "m.room.name"));
    try party.expect(.{ .set_room_topic = .{ .room_id = room, .topic = "new" } }, null);
    try std.testing.expectEqualStrings(
        "{\"topic\":\"new\",\"m.topic\":{\"m.text\":[{\"body\":\"new\"}],\"org.example.lang\":\"en\"},\"org.example.pinned\":true}",
        try lastBody(&party.hub, path ++ "m.room.topic"),
    );
    try party.expect(.{ .set_join_rule = .{ .room_id = room, .rule = .public } }, null);
    try std.testing.expectEqualStrings("{\"join_rule\":\"public\"}", try lastBody(&party.hub, path ++ "m.room.join_rules"));
    try party.expect(.{ .set_join_rule = .{ .room_id = room, .rule = .invite } }, null);
    try std.testing.expectEqualStrings("{\"join_rule\":\"invite\"}", try lastBody(&party.hub, path ++ "m.room.join_rules"));
    try std.testing.expectEqual(4, party.hub.count("PUT "));
}

test "pinning adds to the list on the server and keeps what it does not know" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try govern(&party.hub, alice, admin_levels);
    try party.synced(alice);
    const path = "PUT " ++ rooms_path ++ "state/m.room.pinned_events";
    // Not synced yet, as a pin of someone else a moment ago.
    try party.hub.setState(room, "m.room.pinned_events", "", bob, "{\"pinned\":[\"$a\"],\"org.example.note\":1}");

    try party.expect(.{ .pin_message = .{ .room_id = room, .event_id = "$b", .pinned = true } }, null);
    try std.testing.expectEqualStrings("{\"pinned\":[\"$a\",\"$b\"],\"org.example.note\":1}", try lastBody(&party.hub, path));
    try party.expect(.{ .pin_message = .{ .room_id = room, .event_id = "$b", .pinned = true } }, null);
    try std.testing.expectEqual(1, party.hub.count(path));
    try party.expect(.{ .pin_message = .{ .room_id = room, .event_id = "$a", .pinned = false } }, null);
    try std.testing.expectEqualStrings("{\"pinned\":[\"$b\"],\"org.example.note\":1}", try lastBody(&party.hub, path));
    try party.expect(.{ .pin_message = .{ .room_id = other, .event_id = "$c", .pinned = true } }, null);
    try std.testing.expectEqualStrings("{\"pinned\":[\"$c\"]}", try lastBody(&party.hub, "PUT "));
}

/// The window, signed in as alice with the member list of the room open.
pub const App = struct {
    hub: TestHomeserver,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    state: desktop.State,
    tester: ui.Tester,

    /// Without a `creator`, the room has no create or power level event.
    pub fn start(self: *App, creator: ?Text, levels: Text) !void {
        return self.startWith(creator, levels, null);
    }

    /// Also with the push rules that the server sends first.
    pub fn startWith(self: *App, creator: ?Text, levels: Text, push_rules: ?Text) !void {
        try startHub(&self.hub);
        self.hub.push_rules = push_rules;
        if (creator) |user| try govern(&self.hub, user, levels);
        try self.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"from bob\"}");
        self.tmp = std.testing.tmpDir(.{});
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.state = .{ .io = io, .data_root = self.root };
        try self.tester.init(std.testing.allocator, self.state.uiView(), .{ .width = 1160, .height = 1400 });
        try desktop.settleRequest(&self.state, &self.tester);
        var url: [64]u8 = undefined;
        self.state.server.set(try self.hub.server.baseUrl(&url));
        self.state.user.set("alice");
        self.state.password.set("synthetic");
        try self.tester.clickText("Sign in");
        try desktop.settleRequest(&self.state, &self.tester);
        errdefer self.deinit();
        // Both rooms sync before one is chosen.
        try self.waitText(room);
        try self.open(room);
        try self.waitText("from bob");
        self.state.workspace.side_panel_open = true;
        self.state.workspace.side_panel_tab = .members;
        self.frame();
        try self.waitText("Robert");
    }

    pub fn deinit(self: *App) void {
        self.tester.deinit();
        self.state.deinit();
        self.hub.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    pub fn open(self: *App, id: Text) !void {
        self.state.workspace.pending_select = try gpa.dupe(u8, id);
        self.frame();
    }

    pub fn frame(self: *App) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.1);
    }

    pub fn waitText(self: *App, text: Text) !void {
        // Generous: the machine that runs the tests may be busy.
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (self.tester.hasText(text)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("missing text: {s}\n", .{text});
        return error.TextTimeout;
    }

    pub fn waitGone(self: *App, text: Text) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (!self.tester.hasText(text)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("text stays: {s}\n", .{text});
        return error.TextTimeout;
    }

    pub fn click(self: *App, label: Text) !void {
        try self.tester.clickText(label);
        self.frame();
    }

    pub fn clickLabel(self: *App, label: Text) !void {
        const rect = for (self.tester.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, label)) break self.tester.ctx.rects.get(item.id) orelse continue;
        } else return error.MissingButton;
        self.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.frame();
    }

    pub fn hasLabel(self: *App, label: Text) bool {
        for (self.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return true;
        return false;
    }

    pub fn waitLabel(self: *App, label: Text) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            for (self.tester.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("no element: {s}\n", .{label});
        return error.LabelTimeout;
    }

    pub fn escape(self: *App) void {
        _ = self.tester.shortcut(.{ .key = ui.Shortcut.escape });
        self.frame();
    }

    /// Opens the actions of the message, the only one of the room.
    pub fn messageActions(self: *App) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            for (self.tester.ctx.a11y_items.items) |item| {
                if (!std.mem.eql(u8, item.label, "Message actions")) continue;
                const rect = self.tester.ctx.rects.get(item.id) orelse continue;
                self.tester.secondaryClick(rect.x - 40, rect.y + 6);
                self.frame();
                return;
            }
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.TextTimeout;
    }
};

test "a click on a sender opens their card, which counts what they wrote in every part of the history" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    app.state.workspace.side_panel_open = false;
    app.frame();
    // A click beside the card closes it.
    try app.click("Robert");
    try std.testing.expect(app.tester.hasText("Messages here"));
    // Neither Tab nor a dropped file reaches what is behind.
    for (0..60) |_| {
        app.tester.key(.tab);
        try std.testing.expect(app.tester.ctx.focus != app.state.workspace.draftFor(room).?.last_id);
    }
    app.tester.drop(600, 360, &.{"file:///synthetic"}, "");
    try std.testing.expect(app.state.workspace.staged_notice == null);
    app.tester.click(4, 700);
    app.frame();
    try std.testing.expect(!app.tester.hasText("Messages here"));

    try app.hub.receiveMessage(room, alice, "{\"msgtype\":\"m.text\",\"body\":\"from alice\"}");
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"* new\",\"m.new_content\":{\"msgtype\":\"m.text\",\"body\":\"new\"},\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$event0\"}}");
    // Of an encrypted edit, only the relation can be read.
    try app.hub.receive(room, bob, "m.room.encrypted", "{\"algorithm\":\"m.megolm.v1.aes-sha2\",\"ciphertext\":\"x\",\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$event0\"}}");
    // More than one request reads.
    for (0..2100) |_| try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"again\"}");
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"last one\"}");
    try app.waitText("last one");
    // Not by a click: older messages load meanwhile and move the sender away.
    app.state.workspace.moderation.open(&app.tester.ctx, bob);
    app.frame();
    try app.waitText("Robert");
    try app.waitText("2102");
    for ([_]Text{ "Messages here", "First message", "Last message", "Rooms you share", "In this room" }) |label| try std.testing.expect(app.tester.hasText(label));
    try app.waitText("Remove from room");
    try app.clickLabel("Copy ID");
    try std.testing.expectEqualStrings(bob, app.tester.clipboard.items);
    app.escape();
    try std.testing.expect(!app.tester.hasText("Messages here"));
}

test "denied actions are hidden" {
    var app: App = undefined;
    try app.start(bob, "{\"users\":{\"" ++ bob ++ "\":100}}");
    defer app.deinit();
    try app.click("Robert");
    // Not by the text, which the list of members has too: what is hidden must be known to be denied.
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.moderation.state()) |found| if (found.member != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expect(app.tester.hasText("Admin"));
    for ([_]Text{ "Remove from room", "Ban" }) |label| {
        try std.testing.expect(!app.tester.hasText(label));
    }
    for ([_]Text{ "Add a role", "Take the role Admin away" }) |label| try std.testing.expect(!app.hasLabel(label));
    app.escape();
    try app.messageActions();
    try std.testing.expect(app.tester.hasText("Reply"));
    try std.testing.expect(!app.tester.hasText("Delete"));
    try std.testing.expect(!app.tester.hasText("Pin"));
    app.state.workspace.side_panel_tab = .details;
    app.frame();
    try app.waitText("Invite only");
    try std.testing.expect(!app.tester.hasText("Make public"));
    // Their settings are only told.
    app.state.workspace.manage(room, .general);
    app.frame();
    try app.waitText("Topic: none");
    try std.testing.expectEqual(0, app.state.workspace.moderation.topic.last_id);
}

test "unknown permissions are shown and left to the server" {
    var app: App = undefined;
    try app.start(null, "");
    defer app.deinit();
    try app.click("Robert");
    try app.waitText("Unknown");
    for ([_]Text{ "Remove from room", "Ban" }) |label| try std.testing.expect(app.tester.hasText(label));
    try app.clickLabel("Add a role");
    try app.clickLabel("Moderator");
    try app.waitText("The room's power levels are missing or unreadable, so nothing was changed.");
    try std.testing.expectEqual(0, app.hub.count("PUT "));
}

test "removal asks with the full ID, Cancel sends nothing, and the member leaves with the sync" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    try app.click("Robert");
    try app.waitText("Remove from room");
    try app.click("Remove from room");
    try std.testing.expect(app.tester.hasText("Remove " ++ bob ++ " from the room?"));
    try app.click("Cancel");
    try std.testing.expectEqual(0, app.hub.count("/kick"));
    try app.click("Remove from room");
    try app.click("Confirm removal");
    try app.waitGone("Robert");
    try std.testing.expectEqual(1, app.hub.count("/kick"));
}

test "a failed ban shows beside the member, Retry sends it, and the ban can be undone" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    try app.click("Robert");
    try app.waitText("Ban");
    app.hub.fault = .{ .match = "/ban", .status = "500 Internal Server Error" };
    try app.click("Ban");
    try std.testing.expect(app.tester.hasText("Ban " ++ bob ++ "?"));
    try app.click("Confirm ban");
    try app.waitText("Could not ban: server error");
    try app.click("Retry");
    try app.waitText("Banned users (1)");
    try std.testing.expectEqual(2, app.hub.count("/ban"));
    try app.click("Banned users (1)");
    try app.waitText("Unban");
    try app.click("Unban");
    try app.waitGone("Banned users (1)");
    try std.testing.expectEqual(1, app.hub.count("/unban"));
}

test "an answer for a room that was left is ignored" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    try app.click("Robert");
    try app.waitText("Ban");
    app.hub.fault = .{ .match = "/ban", .status = "500 Internal Server Error" };
    try app.click("Ban");
    try app.tester.clickText("Confirm ban");
    try app.open(other);
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.hub.count("/ban") == 1 and !app.state.workspace.worker.hasPendingActions()) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try app.open(room);
    try app.waitText("Robert");
    try app.click("Robert");
    try app.waitText("Ban");
    try std.testing.expect(!app.tester.hasText("Could not ban: server error"));
}

test "the message of another user is deleted after a confirmation that names the sender" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    try app.messageActions();
    try app.waitText("Delete");
    try app.click("Delete");
    try std.testing.expect(app.tester.hasText("Delete the message of " ++ bob ++ "?"));
    try app.click("Keep");
    try std.testing.expectEqual(0, app.hub.count("/redact/"));
    try app.messageActions();
    try app.click("Delete");
    try app.click("Delete message");
    try app.waitGone("from bob");
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.hub.count("/redact/") > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(1, app.hub.count("/redact/"));
}

test "a message is pinned from its menu, shown from the panel and unpinned" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    try app.messageActions();
    try app.waitText("Pin");
    try app.click("Pin");
    app.state.workspace.side_panel_tab = .pinned;
    try app.waitLabel("Unpin");
    try app.clickLabel("Show message");
    try std.testing.expect(app.state.workspace.search.isTarget("$event0"));
    try app.clickLabel("Unpin");
    try app.waitText("No pinned messages in this room.");
    try std.testing.expectEqual(2, app.hub.count("PUT "));
}

test "the timeline says who pinned which message, marks it, and leads to it" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    app.hub.state_in_timeline = true;
    try app.messageActions();
    try app.waitText("Pin");
    try app.click("Pin");
    try app.waitText("pinned a message.");
    try app.waitText("Pinned");
    try std.testing.expect(app.state.workspace.reader.messages.items.len == 2);
    // It is no message: nothing to answer, and no new one to read.
    try std.testing.expectEqual(0, app.state.workspace.room_states.getPtr(room).?.unread_below_count);
    try app.click("Show message");
    try std.testing.expect(app.state.workspace.search.isTarget("$event0"));
    app.state.workspace.side_panel_tab = .details;
    try app.click("All pinned messages");
    try app.waitLabel("Unpin");
    // Taking the pin back adds no line.
    try app.clickLabel("Unpin");
    try app.waitText("No pinned messages in this room.");
    for (0..20) |_| {
        app.tester.settle(0.05);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    var lines: usize = 0;
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.eql(u8, node.content.text.str, "pinned a message.")) lines += 1;
    }
    try std.testing.expectEqual(1, lines);

    app.hub.fault = .{ .match = "PUT ", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try app.messageActions();
    try app.waitText("Pin");
    try app.click("Pin");
    try app.waitText("Could not pin the message.");
    // It is said once.
    try std.testing.expect(!app.tester.containsText("Action failed"));
}

test "making someone Admin warns that it cannot be undone, and name and join rule change through sync" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    try app.click("Robert");
    try app.waitLabel("Add a role");
    try app.clickLabel("Add a role");
    try app.clickLabel("Admin");
    try std.testing.expect(app.tester.hasText("Change " ++ bob ++ " to Admin?") and app.tester.hasText("You cannot undo this."));
    try app.click("Cancel");
    try std.testing.expectEqual(0, app.hub.count("state/m.room.power_levels"));
    try app.clickLabel("Add a role");
    try app.clickLabel("Admin");
    try app.click("Confirm role");
    // The list of members says "Admin" beside alice all the time.
    for (0..4000) |_| {
        app.frame();
        const moderation = &app.state.workspace.moderation;
        if (moderation.op == null) if (moderation.state()) |found| if (found.member) |member| if (member.level == 100) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    app.escape();

    const ws = &app.state.workspace;
    ws.manage(room, .general);
    app.frame();
    // The field has the name from the start, and nothing to save.
    try app.waitText("Topic");
    try std.testing.expect(!app.tester.hasText("Save name") and !app.tester.hasText("Cancel"));
    ws.moderation.name.set("Attic");
    app.frame();
    try std.testing.expect(app.tester.hasText("Save name"));
    try app.click("Cancel");
    app.frame();
    try std.testing.expect(ws.moderation.name.text().len == 0 and !app.tester.hasText("Save name"));
    ws.moderation.name.set("Lobby");
    app.frame();
    try app.click("Save name");
    try app.waitText("Lobby");
    for (0..4000) |_| {
        app.frame();
        if (std.mem.eql(u8, ws.moderation.state().?.name, "Lobby")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    app.frame();
    try std.testing.expect(!app.tester.hasText("Save name"));
    // A change from elsewhere shows, but not over what is being typed.
    ws.moderation.topic.set("half a topic");
    app.frame();
    try app.hub.setState(room, "m.room.name", "", alice, "{\"name\":\"Hall\"}");
    try app.hub.setState(room, "m.room.topic", "", alice, "{\"topic\":\"theirs\"}");
    for (0..4000) |_| {
        app.frame();
        if (std.mem.eql(u8, ws.moderation.name.text(), "Hall") and std.mem.eql(u8, ws.moderation.state().?.topic, "theirs")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expectEqualStrings("half a topic", ws.moderation.topic.text());
    // Escape forgets it, and only the next one closes the dialog.
    app.escape();
    app.frame();
    try std.testing.expectEqualStrings("theirs", ws.moderation.topic.text());
    try std.testing.expect(ws.managed_id != null);
    app.escape();
    try std.testing.expect(ws.managed_id == null);

    ws.side_panel_tab = .details;
    app.frame();
    try app.waitText("Make public");
    try app.click("Make public");
    // A dialog says what it means. Nothing is sent before it is confirmed.
    const sent = app.hub.count("state/m.room.join_rules");
    try std.testing.expect(app.tester.hasText("Change who can join?") and app.tester.containsText("Anyone will be able to join"));
    try app.click("Cancel");
    try std.testing.expect(!app.tester.hasText("Change who can join?"));
    try app.click("Make public");
    app.escape();
    try std.testing.expect(!app.tester.hasText("Change who can join?") and app.state.workspace.side_panel_open);
    try std.testing.expectEqual(sent, app.hub.count("state/m.room.join_rules"));
    try app.click("Make public");
    try app.click("Confirm");
    try app.waitText("Make invite only");
    try std.testing.expect(!app.tester.hasText("Change who can join?"));
}

test "the room settings open in a dialog, switch pages and leave the conversation as it was" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();

    app.state.workspace.side_panel_tab = .details;
    app.frame();
    try app.waitText("Members and access");
    try app.click("Members and access");
    try app.waitText("Name and topic");
    try app.waitText("Who can join");
    try app.waitText("Name, topic and access");

    try app.click("Members and roles");
    try app.waitText("Robert");
    try app.click("Banned users");
    try app.waitText("No banned users in this room.");

    try app.click("Close");
    try std.testing.expect(app.state.workspace.managed_id == null and !app.tester.hasText("Name, topic and access"));
    try std.testing.expect(app.tester.hasText("from bob") and app.tester.hasText("Members and access"));
}

test "Escape in the room settings first withdraws the open question" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    app.state.workspace.side_panel_tab = .details;
    app.frame();
    try app.waitText("Members and access");
    try app.click("Members and access");
    try app.waitText("Invite only");
    try app.click("Public");
    try std.testing.expect(app.tester.hasText("Change who can join?"));
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try std.testing.expect(!app.tester.hasText("Change who can join?"));
    try std.testing.expect(app.state.workspace.managed_id != null);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try std.testing.expect(app.state.workspace.managed_id == null and app.state.workspace.main_view == .timeline);
}

test "the room settings name a restricted join rule and never calls an unloaded ban list empty" {
    var app: App = undefined;
    try app.start(alice, admin_levels);
    defer app.deinit();
    try app.hub.setState(room, "m.room.join_rules", "", alice, "{\"join_rule\":\"restricted\"}");
    try app.hub.setState(room, "m.room.member", carol, alice, "{\"membership\":\"ban\"}");
    try app.waitText("Banned users (1)");
    app.state.workspace.side_panel_tab = .details;
    app.frame();
    try app.waitText("Restricted");
    app.state.workspace.side_panel_open = false;
    app.state.workspace.manage(room, .general);
    app.frame();
    try std.testing.expect(app.tester.hasText("Who can join"));
    // The card of that rule is the active one, and no other.
    try app.waitText("Space members");
    var cards: usize = 0;
    for (app.tester.ctx.a11y_items.items) |item| {
        for ([_]Text{ "Space members", "Public", "Ask to join", "Invite only" }) |label| if (std.mem.eql(u8, item.label, label)) {
            cards += 1;
            try std.testing.expectEqual(std.mem.eql(u8, label, "Space members"), item.selected);
        };
    }
    try std.testing.expect(cards > 1);
    try app.click("Banned users");
    try std.testing.expect(!app.tester.hasText("No banned users in this room."));
    try app.waitText("Unban");
}
