//! Who is online: what the server says of others in the lists, the open chat and the cards, and what
//! the user says of themselves, which no sync may change.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const Presence = @import("ui/Presence.zig");
const App = @import("moderation_test.zig").App;
const lastBody = @import("moderation_test.zig").lastBody;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const chat = "!chat:matrix.test";
const account_path = "user/%40alice%3Amatrix.test/account_data/";
const own_path = "/_matrix/client/v3/presence/%40alice%3Amatrix.test/status";

fn start(app: *App) !void {
    try app.start(alice, "{}");
    // The first question about the user went to a server that says nothing.
    app.state.workspace.presence.asked.clearRetainingCapacity();
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    app.hub.has_presence = true;
}

fn setAccountData(app: *App, name: Text, content: Text) !void {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const a = app.hub.arena.allocator();
    try app.hub.account_data.put(a, try std.mem.concat(a, u8, &.{ account_path, name }), try std.json.parseFromSliceLeaky(std.json.Value, a, content, .{}));
}

/// Opens a direct chat with Bob.
fn openChat(app: *App) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = chat, .encrypted = false, .members = &.{ alice, bob } });
    }
    try app.hub.setState(chat, "m.room.name", "", bob, "{\"name\":\"Just us\"}");
    for ([_]Text{ alice, bob }) |member| try app.hub.setState(chat, "m.room.member", member, member, "{\"membership\":\"join\"}");
    try setAccountData(app, "m.direct", "{\"" ++ bob ++ "\":[\"" ++ chat ++ "\"]}");
    try app.waitText("Just us");
    try app.open(chat);
    app.frame();
}

/// Whether a screen reader is told both, in one element.
fn isTold(app: *App, name: Text, state: Text) bool {
    for (app.tester.ctx.a11y_items.items) |item| {
        if (std.mem.find(u8, item.label, name) != null and std.mem.find(u8, item.label, state) != null) return true;
    }
    return false;
}

fn waitTold(app: *App, name: Text, state: Text) !void {
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (isTold(app, name, state)) return app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("nobody told: {s}, {s}\n", .{ name, state });
    return error.Timeout;
}

/// Waits until this many more syncs were answered.
fn waitSyncs(app: *App, more: u64) !void {
    const end = app.state.workspace.worker.syncs + more;
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.state.workspace.worker.syncs >= end) return app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn openAccount(app: *App) !void {
    app.state.workspace.settings.is_open = true;
    app.state.workspace.settings.tab = .account;
    app.frame();
    try app.waitText("Status message");
}

/// Clicks once the button stands still, as answers can still move the page.
fn pick(app: *App, label: Text) !void {
    var at: ?ui.Rect = null;
    var still: usize = 0;
    for (0..4000) |_| {
        app.tester.settle(0.05);
        const now = for (app.tester.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, label)) break app.tester.ctx.rects.get(item.id);
        } else null;
        still = if (now != null and std.meta.eql(now, at)) still + 1 else 0;
        at = now;
        if (still == 10) return app.clickLabel(label);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.NeverStill;
}

test "a sync tells how others are, in the list, the open chat, the members and the card" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receivePresence(bob, "{\"presence\":\"unavailable\",\"status_msg\":\"On holiday\\nsecond line\",\"last_active_ago\":5000}");
    try openChat(&app);
    try app.waitText("Unavailable · On holiday");
    try expect(!app.tester.hasText("second line"));
    try waitTold(&app, "Just us", "Unavailable");
    // Under the name, before the buttons. Where it is cut, a screen reader still gets all of it.
    for ([_]struct { f32, bool }{ .{ 1160, true }, .{ 900, false }, .{ 900, true }, .{ 375, false } }) |case| {
        ws.side_panel_open = case[1];
        app.tester.resize(case[0], 1400);
        ws.show_room = true;
        app.frame();
        const line = for (app.tester.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, "Unavailable · On holiday")) break app.tester.ctx.rects.get(item.id).?;
        } else return error.MissingLabel;
        try expect(line.w > 40 and line.x + line.w <= case[0] - 100 and line.y + line.h <= 48);
        try expectEqual(case[0] > 800, app.tester.hasText("Unavailable · On holiday"));
    }
    ws.side_panel_open = true;
    app.tester.resize(1160, 1400);
    ws.side_panel_tab = .members;
    app.frame();
    try waitTold(&app, "bob", "Unavailable");

    ws.moderation.open(&app.tester.ctx, bob);
    app.frame();
    try expect(app.tester.hasText("Unavailable · On holiday"));
    for ([_]struct { Text, Text }{
        .{ "{\"presence\":\"online\",\"currently_active\":true}", "Active now" },
        .{ "{\"presence\":\"online\"}", "Online" },
        .{ "{\"presence\":\"offline\"}", "Offline" },
    }) |case| {
        try app.hub.receivePresence(bob, case[0]);
        try waitTold(&app, "Just us", case[1]);
        try expect(app.tester.hasText(case[1]) and !app.tester.hasText("Unavailable · On holiday"));
    }
    // Nothing may be old.
    ws.worker.offline = true;
    try expectEqual(null, ws.worker.presenceOf(bob));
    ws.worker.offline = false;
}

test "a group says nothing in the list, and an ignored user is hidden everywhere" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try setAccountData(&app, "m.direct", "{\"" ++ bob ++ "\":[\"!room:matrix.test\"]}");
    try app.hub.receivePresence(bob, "{\"presence\":\"online\",\"status_msg\":\"hello\"}");
    try waitTold(&app, "Robert", "Online");
    try expect(!isTold(&app, "!room:matrix.test", "Online") and !app.tester.hasText("Online · hello"));

    try openChat(&app);
    try app.waitText("Online · hello");
    try setAccountData(&app, "m.ignored_user_list", "{\"ignored_users\":{\"" ++ bob ++ "\":{}}}");
    try app.waitGone("Online · hello");
    try expect(!isTold(&app, "Just us", "Online"));
    // It is not asked for either.
    const asked = app.hub.count("GET /_matrix/client/v3/presence/%40bob");
    ws.presence.asked.clearRetainingCapacity();
    ws.worker.presence.deinit();
    try waitSyncs(&app, 3);
    try expectEqual(asked, app.hub.count("GET /_matrix/client/v3/presence/%40bob"));
}

test "a server that says nothing about presence causes no notice, and is asked once" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    try openChat(&app);
    app.state.workspace.moderation.open(&app.tester.ctx, carol);
    app.frame();
    try waitSyncs(&app, 5);
    for ([_]Text{ alice, bob, carol }) |user| {
        var path: [80]u8 = undefined;
        const name = user[1..std.mem.findScalar(u8, user, ':').?];
        try expectEqual(1, app.hub.count(try std.fmt.bufPrint(&path, "GET /_matrix/client/v3/presence/%40{s}%3Amatrix.test/status", .{name})));
    }
    try expect(app.state.workspace.action_notice == null and app.tester.hasText("Synced"));
    for ([_]Text{ "Online", "Offline", "Unavailable" }) |label| try expect(!isTold(&app, "Just us", label));
}

test "the card of the user sets the state, and leads to the profile and to signing out" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receivePresence(alice, "{\"presence\":\"online\"}");
    try waitTold(&app, "Account, ", "Online");
    const openCard = struct {
        fn openCard(x: *App) !void {
            const rect = for (x.tester.ctx.a11y_items.items) |item| {
                if (std.mem.startsWith(u8, item.label, "Account, ")) break x.tester.ctx.rects.get(item.id).?;
            } else return error.NoDock;
            x.tester.click(rect.x + 5, rect.y + 5);
            x.frame();
        }
    }.openCard;
    try openCard(&app);
    try expect(!ws.settings.is_open and app.tester.hasText(alice) and app.tester.hasText("Copy ID"));
    try app.clickLabel("Unavailable");
    try waitTold(&app, "Account, ", "Unavailable");
    // Another state may follow, so it stays until Escape.
    try expect(ws.profile_card.at != null);
    app.escape();
    try expect(ws.profile_card.at == null);
    try openCard(&app);
    try app.click("Sign out");
    try expect(ws.profile_card.at == null and app.state.session != null);
    try app.waitText("Sign out?");
    app.escape();
    ws.settings.is_open = false;
    app.frame();
    try openCard(&app);
    try app.click("Edit profile");
    try expect(ws.settings.is_open and ws.settings.tab == .account and ws.profile_card.at == null);
}

test "the chosen state goes with every sync until the user is online again" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    try app.hub.receivePresence(alice, "{\"presence\":\"online\"}");
    try waitTold(&app, "Account, ", "Online");
    try expectEqual(0, app.hub.count("set_presence="));
    try openAccount(&app);

    inline for (.{ .{ "Appear offline", "offline", "Offline" }, .{ "Unavailable", "unavailable", "Unavailable" } }) |case| {
        try pick(&app, case[0]);
        try waitTold(&app, "Account, ", case[2]);
        try app.waitGone("Working…");
        try expectEqualStrings("{\"presence\":\"" ++ case[1] ++ "\",\"status_msg\":\"\"}", try lastBody(&app.hub, "PUT " ++ own_path));
        const syncs = app.hub.count("&set_presence=" ++ case[1]) + app.hub.count("?set_presence=" ++ case[1]);
        try waitSyncs(&app, 5);
        try expect(app.hub.count("&set_presence=" ++ case[1]) + app.hub.count("?set_presence=" ++ case[1]) >= syncs + 4);
        try expectEqualStrings(case[1], app.hub.seenAs(alice));
    }

    try pick(&app, "Online");
    try waitTold(&app, "Account, ", "Online");
    try app.waitGone("Working…");
    const said = app.hub.count("set_presence=");
    try waitSyncs(&app, 3);
    try expectEqual(said, app.hub.count("set_presence="));
    try expectEqualStrings("online", app.hub.seenAs(alice));
}

test "a status message is saved trimmed, shows in the dock, has a limit and can be cleared" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receivePresence(alice, "{\"presence\":\"online\",\"status_msg\":\"from the phone\"}");
    try openAccount(&app);
    // What another client set is there to be changed.
    try app.waitText("Clear");
    try expectEqualStrings("from the phone", ws.presence.message.text());
    ws.presence.message.set("  At lunch ");
    app.frame();
    try pick(&app, "Save status");
    try waitTold(&app, "Account, ", "Online · At lunch");
    try expectEqualStrings("{\"presence\":\"online\",\"status_msg\":\"At lunch\"}", try lastBody(&app.hub, "PUT " ++ own_path));

    const puts = app.hub.count("PUT " ++ own_path);
    const long: [101 * 2]u8 = @bitCast(@as([101][2]u8, @splat("é".*)));
    const wide: [101]u8 = @splat('W');
    for ([_]struct { Text, Text }{
        .{ &long, "101 characters are too many. At most 100 are allowed." },
        .{ &wide, "101 characters are too many. At most 100 are allowed." },
        .{ "two\nlines", "Use one line only." },
        .{ "bad \xff", "This text cannot be used." },
    }) |case| {
        ws.presence.message.set(case[0]);
        app.frame();
        try pick(&app, "Save status");
        try expect(ws.settings.is_open);
        try expect(app.tester.hasText(case[1]));
    }
    // What is typed stays when another client says something else.
    ws.presence.message.set("typing");
    try app.hub.receivePresence(alice, "{\"presence\":\"online\",\"status_msg\":\"from the tablet\"}");
    try waitTold(&app, "Account, ", "from the tablet");
    try expectEqualStrings("typing", ws.presence.message.text());
    try expectEqual(puts, app.hub.count("PUT " ++ own_path));

    try pick(&app, "Clear");
    try app.waitGone("Clear");
    try expectEqualStrings("{\"presence\":\"online\",\"status_msg\":\"\"}", try lastBody(&app.hub, "PUT " ++ own_path));
    try expectEqualStrings("", ws.presence.message.text());
    try expect(!isTold(&app, "Account, ", "tablet"));
}

test "a refused state goes back to what it was, and says so" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receivePresence(alice, "{\"presence\":\"online\"}");
    try waitTold(&app, "Account, ", "Online");
    try openAccount(&app);
    app.hub.fault = .{ .match = "PUT " ++ own_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try pick(&app, "Appear offline");
    // At once, before the server answers.
    if (ws.presence.running != null) try expect(isTold(&app, "Account, ", "Offline"));
    try app.waitText("Your homeserver does not let you set a status. It stays as it was.");
    try expect(isTold(&app, "Account, ", "Online") and ws.worker.sync_presence == null and app.state.session != null);
    try waitSyncs(&app, 3);
    try expectEqual(0, app.hub.count("set_presence="));

    try pick(&app, "Appear offline");
    try waitTold(&app, "Account, ", "Offline");
    try app.waitGone("Your homeserver does not let you set a status. It stays as it was.");
}

test "a sign-out forgets everyone, and one that fails keeps the user hidden" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const ws = &app.state.workspace;
    try app.hub.receivePresence(alice, "{\"presence\":\"online\"}");
    try app.hub.receivePresence(bob, "{\"presence\":\"online\",\"status_msg\":\"hello\"}");
    try waitTold(&app, "Robert", "Online");
    try openAccount(&app);
    try pick(&app, "Appear offline");
    try waitTold(&app, "Account, ", "Offline");
    try app.waitGone("Working…");

    app.hub.fault = .{ .match = "/logout", .status = "500 Internal Server Error" };
    const visible = app.hub.count("/sync") - app.hub.count("set_presence=offline");
    try desktop.clickSignOut(&app.tester);
    try desktop.settleRequest(&app.state, &app.tester);
    try expect(app.state.session != null);
    try waitSyncs(&app, 3);
    try expectEqual(visible, app.hub.count("/sync") - app.hub.count("set_presence=offline"));
    try expectEqualStrings("offline", app.hub.seenAs(alice));

    try desktop.clickSignOut(&app.tester);
    try desktop.settleRequest(&app.state, &app.tester);
    try expect(app.state.session == null and app.state.sync_presence == null);
    try expect(ws.worker.sync_presence == null and ws.worker.presence.users.count() == 0);
    try expect(ws.presence.asked.count() == 0 and ws.presence.message.text().len == 0);
}

/// The card of the settings and the marks on their own, with made up states.
const Stage = struct {
    preset: usize = 0,
    worker: Inbox.Worker = .{},
    presence: Presence = .{},
    tester: ui.Tester = undefined,

    fn draw(self: *Stage, c: *ui.Context) void {
        const sys = design.presets[self.preset];
        sys.apply(c);
        const root = ui.div(c).column().sizeFull().p(14).gap(20).bg(c.theme.background);
        defer root.end();
        self.presence.view(c, sys, &self.worker, alice);
        Presence.line(c, sys, self.worker.presenceOf(bob).?, .label);
    }
};

test "the status fits in every preset and width, and a long message is cut" {
    var s: Stage = .{};
    s.worker.ready = true;
    defer s.worker.deinit(io);
    defer s.presence.deinit();
    const long: [400]u8 = @splat('w');
    try s.worker.presence.put(alice, .{ .presence = .online, .status_msg = @constCast("At lunch") }, 1);
    try s.worker.presence.put(bob, .{ .presence = .unavailable, .status_msg = @constCast(&long) }, 1);
    try s.tester.init(std.testing.allocator, .init(&s, Stage.draw), .{ .width = 1100, .height = 900 });
    defer s.tester.deinit();
    for (0..design.presets.len) |preset| for ([_][2]f32{ .{ 1100, 900 }, .{ 700, 900 }, .{ 375, 760 } }) |size| {
        s.preset = preset;
        s.tester.resize(size[0], size[1]);
        for ([_]Presence.State{ .online, .unavailable, .offline }) |state| {
            s.worker.sync_presence = state;
            s.tester.ctx.changed = true;
            s.tester.settle(0.2);
            for ([_]Text{ "Status", "Online · At lunch", "Appear offline", "Save status", "Clear" }) |text| {
                const rect = s.tester.findText(text) orelse {
                    std.debug.print("missing: {s}\n", .{text});
                    return error.MissingText;
                };
                try expect(rect.x >= 0 and rect.x + rect.w <= size[0]);
            }
        }
        for (s.tester.ctx.nodes.items) |node| {
            const rect = s.tester.ctx.rects.get(node.id) orelse continue;
            try expect(rect.x + rect.w <= size[0] + 1);
        }
    };
}
