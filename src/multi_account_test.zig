//! Several signed-in accounts in one window without a screen, against the loopback homeserver.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const session_mod = @import("session.zig");
const SecretStore = @import("SecretStore.zig");
const Notify = @import("notify.zig");
const Accounts = @import("Accounts.zig");
const FakeEngine = @import("calls/FakeEngine.zig");
const Preferences = @import("Preferences.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const playback = @import("playback_test.zig");
const press = playback.press;
const has = playback.has;
const audit = @import("z9_desktop_test.zig").audit;
const io = std.testing.io;
const gpa = std.heap.c_allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const alices = "!alices:matrix.test";
const alices_second = "!second:matrix.test";
const bobs = "!bobs:matrix.test";
const shared = "!shared:matrix.test";
const notify_all =
    \\{"global":{"underride":[{"rule_id":".m.rule.message","default":true,"enabled":true,"actions":["notify"],"conditions":[{"kind":"event_match","key":"type","pattern":"m.room.message"}]}]}}
;

/// Takes the wakes of finished work, for a test that sleeps until one comes.
pub var on_main: ?@FieldType(Accounts, "on_main") = null;

pub const App = struct {
    hub: TestHomeserver,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    keyring: SecretStore.Fake = .{},
    notes: Notify.Fake = .{},
    accounts: Accounts,
    tester: ui.Tester,

    /// `record` is what the keyring has, where `{s}` stands for the address of the server.
    pub fn start(self: *App, record: ?Text) !void {
        self.* = .{ .hub = undefined, .tmp = undefined, .root = undefined, .accounts = .{ .io = io }, .tester = undefined };
        try self.hub.start(&.{
            .{ .id = alices, .encrypted = false, .members = &.{ alice, carol } },
            .{ .id = alices_second, .encrypted = false, .members = &.{ alice, carol } },
            .{ .id = bobs, .encrypted = false, .members = &.{ bob, carol } },
            .{ .id = shared, .encrypted = false, .members = &.{ alice, bob, carol } },
        });
        self.hub.push_rules = notify_all;
        try self.hub.register(alice, "ALICEDEV");
        try self.hub.register(bob, "BOBDEV");
        try self.hub.receiveMessage(alices, carol, "{\"msgtype\":\"m.text\",\"body\":\"hello alice\"}");
        try self.hub.receiveMessage(bobs, carol, "{\"msgtype\":\"m.text\",\"body\":\"hello bob\"}");
        self.tmp = std.testing.tmpDir(.{});
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        if (record) |text| {
            var url: [64]u8 = undefined;
            const payload = try std.mem.replaceOwned(u8, gpa, text, "{s}", try self.hub.server.baseUrl(&url));
            defer gpa.free(payload);
            try self.keyring.seed(io, payload);
        }
        const state = try self.accounts.addFirst();
        if (on_main) |call| {
            self.accounts.on_main = call;
            state.workspace.worker.wake = .{ .ctx = &self.accounts, .func = Accounts.wake };
        }
        state.data_root = self.root;
        state.secret_store = self.keyring.store();
        state.workspace.notifications.adapter = self.notes.notify();
        try self.tester.init(std.testing.allocator, self.accounts.uiView(), .{ .width = 1160, .height = 900 });
        try self.settle();
    }

    pub fn deinit(self: *App) void {
        self.tester.deinit();
        self.accounts.deinit();
        self.hub.deinit();
        self.keyring.deinit();
        self.notes.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn frame(self: *App) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.05);
    }

    /// Until `isDone` says so.
    pub fn wait(self: *App, comptime what: Text, arg: anytype, isDone: *const fn (*App, @TypeOf(arg)) bool) !void {
        // Generous: the machine that runs the tests may be busy.
        for (0..4000) |_| {
            self.frame();
            if (isDone(self, arg)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("timeout: " ++ what ++ "\n", .{});
        return error.Timeout;
    }

    fn settle(self: *App) !void {
        try self.wait("a request", {}, struct {
            fn call(app: *App, _: void) bool {
                for (app.accounts.slots.items) |state| if (state.pending != null) return false;
                return true;
            }
        }.call);
        for (self.accounts.slots.items) |state| state.workspace.setup.banner_dismissed = true;
    }

    fn waitText(self: *App, text: Text) !void {
        self.wait("text", text, struct {
            fn call(app: *App, wanted: Text) bool {
                return app.tester.hasText(wanted);
            }
        }.call) catch |err| {
            std.debug.print("missing text: {s}\n", .{text});
            return err;
        };
    }

    fn waitUser(self: *App, user_id: Text) !void {
        try self.wait("the account on the screen", user_id, struct {
            fn call(app: *App, wanted: Text) bool {
                return if (app.accounts.current().session) |s| std.mem.eql(u8, s.user_id, wanted) else false;
            }
        }.call);
        self.accounts.current().workspace.setup.banner_dismissed = true;
        self.frame();
    }

    /// With the form of the account on the screen.
    fn signIn(self: *App, device: usize) !void {
        self.hub.login_device = device;
        const state = self.accounts.current();
        var url: [64]u8 = undefined;
        state.server.set(try self.hub.server.baseUrl(&url));
        state.user.set("synthetic");
        state.password.set("synthetic");
        state.remember = true;
        self.frame();
        try press(&self.tester, "Sign in");
        try self.settle();
    }

    /// Alice and then bob, who has the window.
    pub fn startBoth(self: *App) !void {
        try self.start(null);
        errdefer self.deinit();
        try self.signIn(0);
        try self.waitText(alices_second);
        try self.addAccount();
        try self.signIn(1);
        try self.waitUser(bob);
        try self.waitText(bobs);
    }

    fn addAccount(self: *App) !void {
        try self.openAccounts();
        try press(&self.tester, "Add account");
        try self.waitText("Back to accounts");
    }

    /// As the user does from their name below the room list.
    fn openAccounts(self: *App) !void {
        const t = &self.tester;
        const rect = for (t.ctx.a11y_items.items) |item| {
            if (std.mem.startsWith(u8, item.label, "Account, ")) break t.ctx.rects.get(item.id).?;
        } else return error.MissingButton;
        t.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.frame();
        try press(t, "Switch account");
    }

    pub fn slot(self: *App, user_id: Text) *desktop.State {
        return for (self.accounts.slots.items) |state| {
            if (state.session) |s| if (std.mem.eql(u8, s.user_id, user_id)) break state;
        } else unreachable;
    }

    /// As the menu does, whatever its button says of new messages.
    fn show(self: *App, user_id: Text) !void {
        self.accounts.current().workspace.accounts.request = .{ .show = self.slot(user_id).serial };
        try self.waitUser(user_id);
    }

    fn open(self: *App, room: Text) !void {
        const workspace = &self.accounts.current().workspace;
        workspace.pending_select = try gpa.dupe(u8, room);
        workspace.main_view = .timeline;
        self.frame();
        self.frame();
        try expectEqualStrings(room, workspace.selected.?);
    }

    fn waitRecord(self: *App, users: []const Text) !void {
        try self.wait("the saved record", users, struct {
            fn call(app: *App, wanted: []const Text) bool {
                const payload = (app.keyring.readCopyAlloc(io, gpa) catch return false) orelse return wanted.len == 0;
                defer session_mod.freeSecret(gpa, payload);
                var all = session_mod.decodeAll(gpa, payload) catch return false;
                defer all.deinit(gpa);
                if (all.list.items.len != wanted.len) return false;
                for (all.list.items, wanted) |account, user| if (!std.mem.eql(u8, account.session.user_id, user)) return false;
                return true;
            }
        }.call);
    }
};

test "a saved session of version 1 stays when a second account is added, and both come back" {
    var app: App = undefined;
    try app.start(
        \\{"v":1,"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"}
    );
    defer app.deinit();
    try app.waitUser(alice);
    try app.waitText("hello alice");
    try app.addAccount();
    // Alice goes on meanwhile.
    try expectEqualStrings(alice, app.slot(alice).session.?.user_id);
    try app.signIn(1);
    try app.waitUser(bob);
    try app.waitText("hello bob");
    try expect(!app.tester.hasText(alices));
    // The active one comes first.
    try app.waitRecord(&.{ bob, alice });
    try app.show(alice);
    try app.waitRecord(&.{ alice, bob });

    // The next start.
    app.tester.deinit();
    app.accounts.deinit();
    app.accounts = .{ .io = io };
    const state = try app.accounts.addFirst();
    state.data_root = app.root;
    state.secret_store = app.keyring.store();
    try app.tester.init(std.testing.allocator, app.accounts.uiView(), .{ .width = 1160, .height = 900 });
    try app.settle();
    try app.waitUser(alice);
    try app.wait("both accounts", {}, struct {
        fn call(a: *App, _: void) bool {
            for (a.accounts.slots.items) |s| if (!s.workspace.worker.ready) return false;
            return a.accounts.slots.items.len == 2;
        }
    }.call);
    // Each keeps what it stores in files of its own.
    const Inbox = @import("Inbox.zig");
    var paths: [2][]u8 = undefined;
    for (&paths, [_]Text{ alice, bob }) |*path, user| {
        const s = &app.slot(user).session.?;
        path.* = try (try Inbox.CacheKey.fromSession(app.root, s)).path(".sqlite");
        try std.Io.Dir.cwd().access(io, path.*, .{});
    }
    defer for (paths) |path| gpa.free(path);
    try expect(!std.mem.eql(u8, paths[0], paths[1]));
}

test "switching keeps the draft, the room and the place in the timeline of each account" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    for (0..60) |i| {
        var body: [96]u8 = undefined;
        try app.hub.receiveMessage(alices, carol, try std.fmt.bufPrint(&body, "{{\"msgtype\":\"m.text\",\"body\":\"line {d}\"}}", .{i}));
    }
    // It arrives while bob has the window.
    try app.wait("the sync of alice", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.slot(alice).workspace.worker.syncs > 1;
        }
    }.call);
    app.accounts.current().workspace.draftFor(app.accounts.current().workspace.selected.?).?.set("draft of bob");

    try app.show(alice);
    try app.open(alices);
    try app.waitText("line 59");
    const workspace = &app.slot(alice).workspace;
    workspace.draftFor(alices).?.set("draft of alice");
    app.frame();
    const list = workspace.room_states.getPtr(alices).?.scroll_id;
    for (0..2) |_| {
        app.tester.scroll(700, 400, 150);
        app.frame();
    }
    try app.wait("the timeline to rest", workspace, struct {
        fn call(_: *App, ws: *@import("Workspace.zig")) bool {
            return ws.reader.job == null and !ws.room_states.getPtr(alices).?.list.following();
        }
    }.call);
    try expect(app.tester.ctx.scroll.get(list).? > 0);
    // What is read counts. The offset also changes with the rows above, which get their heights later.
    const line, const top = for (app.tester.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.startsWith(u8, node.content.text.str, "line ") or node.rect.y < 60) continue;
        break .{ try gpa.dupe(u8, node.content.text.str), node.rect.y };
    } else return error.Missing;
    defer gpa.free(line);

    try app.show(bob);
    try expect(app.tester.hasText("draft of bob") and !app.tester.hasText("draft of alice"));
    try app.show(alice);
    try expectEqualStrings(alices, workspace.selected.?);
    try expect(app.tester.hasText("draft of alice") and !app.tester.hasText("draft of bob"));
    try expectEqual(list, workspace.room_states.getPtr(alices).?.scroll_id);
    try std.testing.expectApproxEqAbs(top, app.tester.findText(line).?.y, 1);
}

test "adding an account can be given up, and the same device takes one slot only" {
    var app: App = undefined;
    try app.start(null);
    defer app.deinit();
    // Nowhere to go back to.
    try expect(!app.tester.hasText("Back to accounts"));
    try app.signIn(0);
    try app.waitUser(alice);
    try app.waitText(alices);
    try app.addAccount();
    try expect(!app.tester.hasText(alices));
    app.accounts.current().password.set("synthetic");
    try press(&app.tester, "Back to accounts");
    try app.waitUser(alice);
    try expect(app.tester.hasText(alices));
    app.frame();
    try expectEqual(1, app.accounts.slots.items.len);

    // The server gives the same device again.
    try app.addAccount();
    try app.signIn(0);
    try app.waitUser(alice);
    try app.waitText(alices);
    try expectEqual(1, app.accounts.slots.items.len);
    try app.waitRecord(&.{alice});
}

test "signing out of one account leaves the others signed in, and the last one leads to the form" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    const workspace = &app.accounts.current().workspace;
    workspace.draftFor(bobs).?.set("draft of bob");
    app.frame();
    try app.waitRecord(&.{ bob, alice });
    workspace.askSignOut(&app.tester.ctx, .device);
    app.frame();
    try desktop.confirmSignOut(&app.tester);
    try app.waitUser(alice);
    try app.waitRecord(&.{alice});
    try expect(app.hub.count("/logout") == 0);
    // Says whose end that was.
    try expect(app.tester.hasText("bob: Signed out on this device. Could not notify the server."));
    try expect(!app.tester.hasText("draft of bob") and !app.tester.hasText(bobs));
    try app.wait("the end of the slot", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.accounts.slots.items.len == 1;
        }
    }.call);
    // Alice still syncs.
    try app.hub.receiveMessage(alices, carol, "{\"msgtype\":\"m.text\",\"body\":\"still here\"}");
    try app.open(alices);
    try app.waitText("still here");

    app.accounts.current().workspace.askSignOut(&app.tester.ctx, .device);
    app.frame();
    try desktop.confirmSignOut(&app.tester);
    try app.waitText("Sign in to Matrix");
    try app.waitRecord(&.{});
}

test "a session that the server ended goes alone" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    app.slot(alice).workspace.worker.invalid_reason = session_mod.invalid_session_message;
    try app.wait("the end of the slot", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.accounts.slots.items.len == 1;
        }
    }.call);
    try app.waitUser(bob);
    try expect(app.tester.hasText(bobs));
    // Bob is told why alice is gone.
    try expect(app.tester.hasText("alice: " ++ session_mod.invalid_session_message));
    try app.tester.clickText("Dismiss");
    app.frame();
    try expect(!app.tester.hasText("alice: " ++ session_mod.invalid_session_message));
}

test "two hidden accounts that end at once are both told of" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    try app.hub.register(carol, "CAROLDEV");
    try app.addAccount();
    try app.signIn(2);
    try app.waitUser(carol);
    for ([_]Text{ alice, bob }) |user| app.slot(user).workspace.worker.invalid_reason = session_mod.invalid_session_message;
    for (0..2) |_| {
        try app.wait("a farewell", {}, struct {
            fn call(a: *App, _: void) bool {
                return a.accounts.current().farewell != null;
            }
        }.call);
        app.frame();
        const user = if (app.tester.hasText("alice: " ++ session_mod.invalid_session_message)) alice else bob;
        try expectEqualStrings(user, app.accounts.current().farewell.?.user_id.?);
        try app.tester.clickText("Dismiss");
    }
    try app.wait("the end of the slots", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.accounts.slots.items.len == 1;
        }
    }.call);
    try expectEqual(null, app.accounts.current().farewell);
}

test "accounts that lost the connection come back by themselves, hidden or not, each in its own time" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    const Lost = struct {
        fn all(a: *App, _: void) bool {
            for (a.accounts.slots.items) |state| if (state.workspace.worker.reconnect_at == null) return false;
            return true;
        }
        /// Nothing but the timer wakes the window up then.
        fn idle(a: *App, _: void) bool {
            if (!all(a, {})) return false;
            const next = a.tester.ctx.frame_in orelse return false;
            return !a.tester.ctx.animating and next > 5 and next <= 30;
        }
        fn none(a: *App, _: void) bool {
            for (a.accounts.slots.items) |state| if (!state.workspace.worker.ready or state.workspace.worker.isConnectionLost()) return false;
            return true;
        }
    };
    for ([_]Text{ alice, bob }) |user| app.slot(user).workspace.worker.offline = true;
    // The syncs that ran are over then.
    try app.wait("the first plans", {}, Lost.all);
    // As after a long time without a network.
    for ([_]Text{ alice, bob }) |user| {
        const worker = &app.slot(user).workspace.worker;
        worker.ready = false;
        worker.reconnects = 9;
        worker.reconnect_at = null;
    }
    try app.wait("an idle window", {}, Lost.idle);
    const plans = [_]std.Io.Timestamp{ app.slot(alice).workspace.worker.reconnect_at.?, app.slot(bob).workspace.worker.reconnect_at.? };
    try expect(plans[0].nanoseconds != plans[1].nanoseconds);
    try expect(app.tester.hasText("Offline. Rooms show what is stored on this device."));
    for ([_]Text{ alice, bob }) |user| app.slot(user).workspace.worker.reconnect_at = .now(io, .awake);
    try app.wait("the connections", {}, Lost.none);
    app.frame();
    try expect(!app.tester.hasText("Offline. Rooms show what is stored on this device."));
}

test "the keyring on another try gives no account a second slot" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    try app.waitRecord(&.{ bob, alice });
    try app.addAccount();
    // As after a start with a locked keyring.
    app.accounts.current().store_state = .read_failed;
    app.frame();
    const hidden = [_]u32{ app.slot(alice).serial, app.slot(bob).serial };
    try app.tester.clickText("Retry keyring");
    for (0..4000) |_| {
        app.frame();
        // At no time do two workers have the files of one account.
        for ([_]Text{ alice, bob }) |user| {
            var n: usize = 0;
            for (app.accounts.slots.items) |state| if (state.session) |s| {
                n += @intFromBool(std.mem.eql(u8, s.user_id, user));
            };
            try expectEqual(1, n);
        }
        if (app.accounts.current().session != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try app.waitUser(bob);
    try expectEqual(2, app.accounts.slots.items.len);
    try expectEqual(hidden[0], app.slot(alice).serial);
    try expect(hidden[1] != app.slot(bob).serial);
    try app.waitText(bobs);
    try app.waitRecord(&.{ bob, alice });
}

test "there are at most eight accounts, and hidden ones word their notices in the chosen language" {
    var app: App = undefined;
    try app.start(null);
    defer app.deinit();
    var url: [64]u8 = undefined;
    const base_url = try app.hub.server.baseUrl(&url);
    var record: std.Io.Writer.Allocating = .init(gpa);
    defer record.deinit();
    try record.writer.writeAll("{\"v\":2,\"accounts\":[");
    inline for (0..Accounts.max + 1) |i| {
        const user_id = std.fmt.comptimePrint("@user{d}:matrix.test", .{i});
        const device_id = std.fmt.comptimePrint("DEV{d}", .{i});
        try app.hub.register(user_id, device_id);
        if (i > 0) try record.writer.writeByte(',');
        try record.writer.print("{f}", .{std.json.fmt(.{ .base_url = base_url, .user_id = user_id, .device_id = device_id, .access_token = "tok-" ++ device_id }, .{})});
    }
    try record.writer.writeAll("]}");
    try app.keyring.seed(io, record.written());
    const first = app.accounts.current();
    first.store_state = .read_failed;
    first.workspace.settings.language = .it;
    app.frame();
    try app.tester.clickText("Riprova con il portachiavi");
    try app.wait("the accounts", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.accounts.slots.items.len == Accounts.max and a.accounts.current().session != null;
        }
    }.call);
    for (app.accounts.slots.items[1..]) |state| {
        try expect(state.workspace.system == null);
        try expectEqual(.it, state.workspace.locale());
    }
    // Neither the menu nor a request makes a ninth.
    const menu = &app.accounts.current().workspace.accounts;
    menu.open(&app.tester.ctx);
    app.frame();
    try expect(app.tester.hasText("Zatrix mantiene l'accesso a un massimo di 8 account."));
    try expect(!app.tester.hasText("Aggiungi account"));
    menu.request = .add;
    app.frame();
    try expectEqual(Accounts.max, app.accounts.slots.items.len);
}

test "a saved account that the server refuses does not take the others with it" {
    var app: App = undefined;
    try app.start(
        \\{"v":2,"active":1,"accounts":[
        \\{"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"},
        \\{"base_url":"{s}","user_id":"@bob:matrix.test","device_id":"GONE","access_token":"tok-GONE"}]}
    );
    defer app.deinit();
    try app.waitUser(alice);
    // Alice is told whose session it was.
    try expect(app.tester.hasText("bob: " ++ session_mod.invalid_session_message) or app.tester.hasText("bob: " ++ session_mod.mismatched_session_message));
    try app.waitText("hello alice");
    try app.waitRecord(&.{alice});
}

/// The program ends and starts again. Nothing of the server is awaited.
fn restart(app: *App) !void {
    app.tester.deinit();
    app.accounts.deinit();
    try launch(app);
}

fn launch(app: *App) !void {
    app.accounts = .{ .io = io };
    const state = try app.accounts.addFirst();
    state.data_root = app.root;
    state.secret_store = app.keyring.store();
    state.workspace.notifications.adapter = app.notes.notify();
    try app.tester.init(std.testing.allocator, app.accounts.uiView(), .{ .width = 1160, .height = 900 });
}

/// The server takes the requests for `whoami` and does not answer until `hold_request` is false.
fn holdCheck(app: *App) void {
    app.hub.hold_target = "account/whoami";
    app.hub.hold_request.store(true, .release);
}

fn requests(app: *App) usize {
    return app.hub.server.requests.load(.acquire);
}

test "the rooms of the last time show while the server does not answer, and nothing is sent before it knows the session" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    try app.show(alice);
    try app.waitRecord(&.{ alice, bob });
    holdCheck(&app);
    defer app.hub.hold_request.store(false, .release);
    app.tester.deinit();
    app.accounts.deinit();
    const before = requests(&app);
    // Those that the server holds are not in its log.
    const answered = app.hub.count("");
    try launch(&app);
    try app.waitUser(alice);
    try app.waitText(alices_second);
    try app.open(alices);
    try app.waitText("hello alice");
    // Those of the other account too, behind it.
    try app.wait("the rooms of bob", before + 2, struct {
        fn call(a: *App, wanted: usize) bool {
            return a.accounts.slots.items.len == 2 and a.slot(bob).workspace.worker.rooms.items.len == 2 and requests(a) == wanted;
        }
    }.call);
    const state = app.slot(alice);
    const workspace = &state.workspace;
    try expect(!state.session_verified and !workspace.worker.verified and !workspace.worker.ready);
    try expect(!app.tester.hasText("Synced") and !app.tester.hasText("Online"));
    _ = workspace.worker.enqueueText(alices, "sent early").?;
    for (0..20) |_| {
        app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expectEqual(before + 2, requests(&app));
    try expectEqual(answered, app.hub.count(""));

    app.hub.hold_request.store(false, .release);
    try app.wait("the message", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.hub.count("/send/m.room.message/") == 1 and a.slot(alice).workspace.worker.ready;
        }
    }.call);
    try expect(state.session_verified);
    try app.waitRecord(&.{ alice, bob });
}

/// How many pictures of this color are drawn from their pixels.
fn drawnIn(app: *App, color: [4]u8) usize {
    var count: usize = 0;
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .image and node.content.image.source == .pixels and std.mem.eql(u8, node.content.image.source.pixels.bgra[0..4], &color)) count += 1;
    }
    return count;
}

test "the pictures of the last time come from the disk while the server does not answer, and others once it does" {
    const a = std.testing.allocator;
    const red: [4]u8 = .{ 0, 0, 255, 255 };
    const green: [4]u8 = .{ 0, 255, 0, 255 };
    const blue: [4]u8 = .{ 255, 0, 0, 255 };
    var files: [3][]u8 = undefined;
    for (&files, [_][4]u8{ red, green, blue }) |*file, color| {
        var pixels: [96 * 96][4]u8 = @splat(color);
        file.* = try ui.png.encode(a, .{ .bytes = std.mem.sliceAsBytes(&pixels), .width = 96, .height = 96 });
    }
    defer for (files) |file| a.free(file);
    const shows = struct {
        fn call(app: *App, color: [4]u8) bool {
            return drawnIn(app, color) > 0;
        }
    }.call;

    var app: App = undefined;
    try app.start(
        \\{"v":1,"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"}
    );
    defer app.deinit();
    try app.waitText("hello alice");
    var buffer: [256]u8 = undefined;
    try app.hub.setState(alices, "m.room.avatar", "", carol, try std.fmt.bufPrint(&buffer, "{{\"url\":\"{s}\"}}", .{try app.hub.addMedia(files[0])}));
    try app.hub.receiveMessage(alices, carol, try std.fmt.bufPrint(&buffer, "{{\"msgtype\":\"m.image\",\"body\":\"photo\",\"url\":\"{s}\",\"info\":{{\"mimetype\":\"image/png\",\"w\":96,\"h\":96,\"size\":500}}}}", .{try app.hub.addMedia(files[1])}));
    try app.open(alices);
    try app.wait("the picture of the room", red, shows);
    try app.wait("the photo", green, shows);
    // One that the server does not give, so the disk has none of it.
    app.hub.fault = .{ .match = "/media/thumbnail/", .status = "500 Internal Server Error" };
    try app.hub.setState(alices_second, "m.room.avatar", "", carol, try std.fmt.bufPrint(&buffer, "{{\"url\":\"{s}\"}}", .{try app.hub.addMedia(files[2])}));
    try app.wait("the refused picture", {}, struct {
        fn call(app_now: *App, _: void) bool {
            return app_now.hub.count("/media/thumbnail/") == 2;
        }
    }.call);

    holdCheck(&app);
    defer app.hub.hold_request.store(false, .release);
    try restart(&app);
    const asked = app.hub.count("/media/");
    try app.waitText(alices_second);
    try app.open(alices);
    try app.wait("the picture of the room from the disk", red, shows);
    try app.wait("the photo from the disk", green, shows);
    const worker = &app.slot(alice).workspace.worker;
    try expect(!worker.verified and !worker.ready);
    try expectEqual(0, drawnIn(&app, blue));
    try expectEqual(asked, app.hub.count("/media/"));

    // What the disk did not have is not given up.
    app.hub.hold_request.store(false, .release);
    try app.wait("the picture from the server", blue, shows);
    try expectEqual(asked + 1, app.hub.count("/media/"));
}

test "a session that ended while the program was closed goes with the rooms it showed, and another account comes" {
    for ([_]struct { status: Text, body: Text, message: Text }{
        .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"synthetic\"}", .message = session_mod.invalid_session_message },
        .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"OTHER\"}", .message = session_mod.mismatched_session_message },
    }) |case| {
        var app: App = undefined;
        try app.start(
            \\{"v":2,"accounts":[{"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"}]}
        );
        defer app.deinit();
        try app.waitText("hello alice");
        // Bob is known to the server, and comes with the next start.
        var url: [64]u8 = undefined;
        const record = try std.mem.replaceOwned(u8, gpa,
            \\{"v":2,"accounts":[{"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"},
            \\{"base_url":"{s}","user_id":"@bob:matrix.test","device_id":"BOBDEV","access_token":"tok-BOBDEV"}]}
        , "{s}", try app.hub.server.baseUrl(&url));
        defer gpa.free(record);
        try app.keyring.seed(io, record);
        holdCheck(&app);
        defer app.hub.hold_request.store(false, .release);
        try restart(&app);
        try app.waitUser(alice);
        try app.waitText(alices_second);
        // For alice alone.
        {
            app.hub.mutex.lockUncancelable(io);
            defer app.hub.mutex.unlock(io);
            _ = app.hub.users.swapRemove("ALICEDEV");
            if (std.mem.startsWith(u8, case.status, "200")) try app.hub.users.put(app.hub.arena.allocator(), "ALICEDEV", carol);
        }
        const syncs = app.hub.count("/sync");
        app.hub.hold_request.store(false, .release);
        try app.waitUser(bob);
        try app.waitText("hello bob");
        try expect(app.tester.hasText(app.tester.ctx.print("{s}: {s}", .{ "alice", case.message })));
        try expect(!app.tester.hasText(alices_second) and !app.tester.hasText("hello alice"));
        try expectEqual(1, app.accounts.slots.items.len);
        try app.waitRecord(&.{bob});
        try expect(app.hub.count("/sync") > syncs);
    }
}

test "a connection that drops during the check leaves the rooms, offline" {
    var app: App = undefined;
    try app.start(
        \\{"v":1,"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"}
    );
    defer app.deinit();
    try app.waitText("hello alice");
    holdCheck(&app);
    defer app.hub.hold_request.store(false, .release);
    try restart(&app);
    try app.waitText(alices_second);
    try expect(!app.tester.hasText("Offline. Rooms show what is stored on this device."));
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        // No answer that HTTP knows.
        app.hub.fault = .{ .match = "account/whoami", .status = "" };
    }
    app.hub.hold_request.store(false, .release);
    try app.waitText("Offline. Rooms show what is stored on this device.");
    try expect(app.tester.hasText(alices_second));
    try expect(!app.slot(alice).workspace.worker.verified);
    try app.waitRecord(&.{alice});

    try app.tester.clickText("Retry");
    try app.wait("the sync", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.slot(alice).workspace.worker.ready;
        }
    }.call);
}

test "a token that expired while the program was closed is renewed once, and a keyring that refuses it is told of" {
    for ([_]bool{ false, true }) |refuses| {
        var app: App = undefined;
        try app.start(
            \\{"v":1,"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"}
        );
        defer app.deinit();
        try app.waitText("hello alice");
        var url: [64]u8 = undefined;
        const base_url = try app.hub.server.baseUrl(&url);
        const record = try std.mem.replaceOwned(u8, gpa,
            \\{"v":1,"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-OLD","refresh_token":"ref-ALICEDEV-0","crypto_passphrase":"synthetic-passphrase","oauth_client_id":"synthetic-client","oauth_token_endpoint":"{s}/oauth/token"}
        , "{s}", base_url);
        defer gpa.free(record);
        try app.keyring.seed(io, record);
        app.keyring.fail_save = refuses;
        const saves = app.keyring.save_calls;
        try restart(&app);
        try app.waitText(alices_second);
        try app.wait("the sync", {}, struct {
            fn call(a: *App, _: void) bool {
                return a.slot(alice).workspace.worker.ready;
            }
        }.call);
        try expectEqual(1, app.hub.count("POST /oauth/token"));
        try expectEqualStrings("ref-ALICEDEV-1", app.slot(alice).session.?.refresh_token.?);
        try expectEqual(refuses, app.tester.hasText(session_mod.save_warning_message));
        if (refuses) {
            app.keyring.fail_save = false;
            continue;
        }
        try expectEqual(saves + 1, app.keyring.save_calls);
        var all = blk: {
            const payload = (try app.keyring.readCopyAlloc(io, gpa)).?;
            defer session_mod.freeSecret(gpa, payload);
            break :blk try session_mod.decodeAll(gpa, payload);
        };
        defer all.deinit(gpa);
        try expectEqualStrings("ref-ALICEDEV-1", all.list.items[0].session.refresh_token.?);
    }
}

test "the keyring on another try does not end a session that runs with the tokens it saved long ago" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    try app.waitRecord(&.{ bob, alice });
    var url: [64]u8 = undefined;
    const record = try std.mem.replaceOwned(u8, gpa,
        \\{"v":2,"accounts":[{"base_url":"{s}","user_id":"@bob:matrix.test","device_id":"BOBDEV","access_token":"tok-GONE"},
        \\{"base_url":"{s}","user_id":"@alice:matrix.test","device_id":"ALICEDEV","access_token":"tok-ALICEDEV"}]}
    , "{s}", try app.hub.server.baseUrl(&url));
    defer gpa.free(record);
    try app.keyring.seed(io, record);
    try app.addAccount();
    app.accounts.current().store_state = .read_failed;
    app.frame();
    try app.tester.clickText("Retry keyring");
    try app.settle();
    try app.waitUser(bob);
    try app.wait("both accounts", {}, struct {
        fn call(a: *App, _: void) bool {
            for (a.accounts.slots.items) |s| if (!s.workspace.worker.ready) return false;
            return a.accounts.slots.items.len == 2;
        }
    }.call);
    try expectEqualStrings("tok-BOBDEV", app.slot(bob).session.?.access_token);
}

test "a click on a notification shows its account, and those of an account that signed out lead nowhere" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    // Bob has the window, so nobody reads what alice gets.
    try app.hub.receiveMessage(alices_second, carol, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    const waitShown = struct {
        fn call(a: *App, n: usize) bool {
            a.notes.mutex.lockUncancelable(io);
            defer a.notes.mutex.unlock(io);
            return a.notes.shown.items.len >= n;
        }
    }.call;
    try app.wait("a notification", @as(usize, 1), waitShown);
    const first = app.notes.shown.items[0].id;
    // Something that was typed there stays.
    const settings = &app.accounts.current().workspace.settings;
    settings.is_open = true;
    app.notes.activate(first);
    for (0..20) |_| app.frame();
    try expect(settings.is_open);
    try expectEqualStrings(bob, app.accounts.current().session.?.user_id);
    settings.is_open = false;
    try app.waitUser(alice);
    try app.waitText("news");
    try expectEqualStrings(alices_second, app.accounts.current().workspace.selected.?);

    try app.show(bob);
    try app.hub.receiveMessage(alices_second, carol, "{\"msgtype\":\"m.text\",\"body\":\"more\"}");
    try app.wait("another notification", @as(usize, 2), waitShown);
    const second = app.notes.shown.items[1].id;
    try app.show(alice);
    app.accounts.current().workspace.askSignOut(&app.tester.ctx, .device);
    app.frame();
    try desktop.confirmSignOut(&app.tester);
    try app.waitUser(bob);
    app.notes.activate(second);
    for (0..20) |_| app.frame();
    try expectEqualStrings(bob, app.accounts.current().session.?.user_id);
    try expectEqual(null, app.accounts.current().workspace.notifications.target);
}

test "a link from outside opens in the only account that is in its room" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    Accounts.openUrls(&app.accounts, &.{"matrix:roomid/second:matrix.test"});
    try app.waitUser(alice);
    try app.wait("the room", {}, struct {
        fn call(a: *App, _: void) bool {
            return std.mem.eql(u8, a.accounts.current().workspace.selected orelse "", alices_second);
        }
    }.call);
    // Both are in this one, so nothing changes hands. A second start hands links over the same way.
    Accounts.startedAgain(&app.accounts, "");
    try expectEqual(null, app.accounts.link.get());
    Accounts.startedAgain(&app.accounts, "matrix:roomid/shared:matrix.test");
    try app.wait("the shared room", {}, struct {
        fn call(a: *App, _: void) bool {
            return std.mem.eql(u8, a.accounts.current().workspace.selected orelse "", shared);
        }
    }.call);
    try expectEqualStrings(alice, app.accounts.current().session.?.user_id);
    // Neither is here: the account on the screen asks.
    Accounts.openUrls(&app.accounts, &.{"matrix:roomid/unknown:matrix.test"});
    try app.wait("the question", {}, struct {
        fn call(a: *App, _: void) bool {
            return a.accounts.current().workspace.create.is_open;
        }
    }.call);
    try expectEqualStrings(alice, app.accounts.current().session.?.user_id);
}

test "a call rings in every account, and only one at a time has the devices" {
    var app: App = undefined;
    var engine: FakeEngine = .{};
    try engine.start();
    defer engine.deinit();
    try app.startBoth();
    defer app.deinit();
    for (app.accounts.slots.items) |state| state.workspace.calls.opener = .{ .ctx = &engine, .open = FakeEngine.open };
    app.frame();
    const invite = "{\"call_id\":\"one\",\"version\":\"1\",\"party_id\":\"CAROL\",\"lifetime\":90000,\"offer\":{\"type\":\"offer\",\"sdp\":\"v=0 fake offer 1 microphone\"}}";
    try app.hub.receiveAt(std.Io.Clock.real.now(io).toMilliseconds(), alices, carol, "m.call.invite", invite);
    try app.waitText("Incoming call for alice");
    try app.tester.clickText("Switch account");
    try app.waitUser(alice);
    try press(&app.tester, "Accept");
    try expect(app.slot(alice).workspace.calls.isBusy());

    try app.show(bob);
    // The call goes on, and bob cannot start one beside it.
    // The media starts once the server answered about its relay.
    try app.wait("the media", &engine, struct {
        fn call(_: *App, fake: *FakeEngine) bool {
            return fake.session != null;
        }
    }.call);
    try expect(app.slot(alice).workspace.calls.isBusy());
    try expect(!app.slot(bob).workspace.calls.isAvailable());
    const note = "alice is in a call. Another one can start after it.";
    try app.waitText(note);
    const workspace = &app.slot(bob).workspace;
    // Nor join one in a room, or try the devices, and both say why.
    try app.hub.setState(bobs, "m.room.create", "", carol, "{\"room_version\":\"11\",\"type\":\"org.matrix.msc3401.call\"}");
    try app.wait("the call room", workspace, struct {
        fn call(_: *App, ws: *@import("Workspace.zig")) bool {
            for (ws.worker.rooms.items) |room| if (std.mem.eql(u8, room.id, bobs)) return room.is_call;
            return false;
        }
    }.call);
    try app.open(bobs);
    try press(&app.tester, "Show the call");
    app.frame();
    try expectEqual(.idle, workspace.rtc.?.session.machine.state);
    var notes: usize = 0;
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .text) notes += @intFromBool(std.mem.eql(u8, node.content.text.str, note));
    }
    try expectEqual(2, notes);
    workspace.settings.tab = .calls;
    workspace.settings.is_open = true;
    app.frame();
    try expect(app.tester.hasText("The preview is not available during a call."));
    workspace.calls.setPreview(true);
    try expect(!workspace.calls.is_previewing and workspace.calls.engine == null);
    workspace.settings.is_open = false;
    app.slot(alice).workspace.calls.hangup();
    app.frame();
    app.frame();
    try expect(app.slot(bob).workspace.calls.isAvailable());
    try expectEqual(null, app.slot(alice).workspace.calls.engine);
}

test "the menu lists the accounts for the keyboard and screen readers, with what waits in them" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    app.hub.unread = .{ .room = alices, .count = 3 };
    try app.hub.receiveMessage(alices, carol, "{\"msgtype\":\"m.text\",\"body\":\"news\"}");
    const t = &app.tester;
    try app.wait("the badge", {}, struct {
        fn call(a: *App, _: void) bool {
            for (a.tester.ctx.a11y_items.items) |item| if (std.mem.endsWith(u8, item.label, ", Accounts, Unread: 3")) return true;
            return false;
        }
    }.call);
    const workspace = &app.accounts.current().workspace;
    try app.openAccounts();
    try expect(has(t, "alice, Unread: 3") and has(t, "bob") and has(t, "Add account"));
    for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, "bob")) try expect(item.selected);
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try expect(workspace.accounts.at == null and !has(t, "Add account"));

    // Also from the command palette, in Italian, and in a narrow window.
    workspace.settings.language = .it;
    for ([_][2]f32{ .{ 1160, 900 }, .{ 375, 640 } }) |size| {
        t.resize(size[0], size[1]);
        workspace.show_room = false;
        app.frame();
        _ = t.shortcut(.{ .key = 'p', .cmd = true, .shift = true });
        workspace.command_query.set("Cambia account");
        app.frame();
        try press(t, "Cambia account, Account");
        app.frame();
        try expect(has(t, "Aggiungi account") and has(t, "alice, Non letti: 3"));
        try expectEqual(0, try audit(t, "accounts", .it));
        _ = t.shortcut(.{ .key = ui.Shortcut.escape });
        app.frame();
    }
    try expect(has(t, "Account, Non letti: 3"));

    // Right to left, the room list and its menu are on the other side.
    t.resize(1160, 900);
    workspace.customization.rtl = true;
    app.frame();
    const dock = for (t.ctx.a11y_items.items) |item| {
        if (std.mem.startsWith(u8, item.label, "Account, bob, ") and std.mem.endsWith(u8, item.label, ", Account, Non letti: 3")) break t.ctx.rects.get(item.id).?;
    } else return error.MissingButton;
    t.click(dock.x + dock.w / 2, dock.y + dock.h / 2);
    app.frame();
    try press(t, "Cambia account");
    app.frame();
    const row = for (t.ctx.a11y_items.items) |item| {
        if (std.mem.eql(u8, item.label, "Aggiungi account")) break t.ctx.rects.get(item.id).?;
    } else return error.NoMenu;
    try expect(row.x > 1160 / 2 and row.x + row.w <= 1160);
    try expectEqual(0, try audit(t, "accounts right to left", .it));
    try press(t, "alice, Non letti: 3");
    try app.waitUser(alice);
}

test "a choice in the settings holds for every account, and is written once" {
    var app: App = undefined;
    try app.startBoth();
    defer app.deinit();
    const state = app.accounts.current();
    _ = state.preferences.load(io, app.root);
    state.workspace.settings.show_typing = false;
    state.workspace.settings.desktop_notifications = false;
    app.frame();
    try expect(!app.slot(alice).workspace.settings.desktop_notifications);
    try app.show(alice);
    try expect(!app.accounts.current().workspace.settings.show_typing);
    app.accounts.current().workspace.settings.send_read_receipts = false;
    app.frame();
    app.frame();
    var stored: Preferences = .{};
    const choices = stored.load(io, app.root);
    try expect(!choices.app.show_typing and !choices.app.send_read_receipts and !choices.app.desktop_notifications);
}
