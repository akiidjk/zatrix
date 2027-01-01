//! Calls as the user sees them, in a window without a screen: the banner, the full view, the small
//! picture, the settings and the timeline. The peer is a script, and the media engine is a fake.
const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const design = @import("design.zig");
const relations = @import("relations_test.zig");
const playback = @import("playback_test.zig");
const rtc_rooms = @import("rtc_rooms_test.zig");
const Notify = @import("notify.zig");
const Preferences = @import("Preferences.zig");
const Settings = @import("ui/Settings.zig");
const Controller = @import("calls/Controller.zig");
const DirectCall = @import("calls/DirectCall.zig");
const FakeEngine = @import("calls/FakeEngine.zig");
const Ringtone = @import("calls/Ringtone.zig");
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const press = playback.press;
const has = playback.has;
const Text = []const u8;
const alice = "@alice:matrix.test";
const bob = relations.bob;
const room = relations.plain;

const answer = "\"answer\":{\"type\":\"answer\",\"sdp\":\"v=0 fake answer 1 microphone\"}";
const video_answer = "\"answer\":{\"type\":\"answer\",\"sdp\":\"v=0 fake answer 1 microphone camera\"}";
const candidates = "\"candidates\":[{\"candidate\":\"candidate:1 udp 192.0.2.9\",\"sdpMid\":\"0\",\"sdpMLineIndex\":0}]";

const App = struct {
    base: relations.App,
    fake: FakeEngine,
    notes: Notify.Fake,

    /// Alice is in a direct chat with bob.
    fn start(self: *App, width: f32) !void {
        self.fake = .{};
        try self.fake.start();
        errdefer self.fake.deinit();
        self.notes = .{};
        try self.base.start(width);
        errdefer self.base.deinit();
        self.calls().opener = .{ .ctx = &self.fake, .open = FakeEngine.open };
        self.base.state.workspace.notifications.adapter = self.notes.notify();
        try self.setDirect();
        for (0..4000) |_| {
            self.base.frame();
            if (has(self.t(), "Start a voice call")) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.NoCallButton;
    }

    fn setDirect(self: *App) !void {
        const hub = &self.base.hub;
        {
            hub.mutex.lockUncancelable(io);
            defer hub.mutex.unlock(io);
            const a = hub.arena.allocator();
            try hub.account_data.put(a, "user/%40alice%3Amatrix.test/account_data/m.direct", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"" ++ bob ++ "\":[\"" ++ room ++ "\"]}", .{}));
        }
        try hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"direct now\"}");
        try self.base.waitText("direct now");
    }

    fn deinit(self: *App) void {
        self.base.deinit();
        self.notes.deinit();
        self.fake.deinit();
    }

    fn t(self: *App) *ui.Tester {
        return &self.base.tester;
    }

    fn calls(self: *App) *Controller {
        return &self.base.state.workspace.calls;
    }

    fn say(self: *App, kind: Text, call_id: Text, extra: Text) !void {
        const content = try std.fmt.allocPrint(std.testing.allocator, "{{\"call_id\":\"{s}\",\"version\":\"1\",\"party_id\":\"BOB\"{s}{s}}}", .{ call_id, if (extra.len > 0) "," else "", extra });
        defer std.testing.allocator.free(content);
        try self.base.hub.receive(room, bob, kind, content);
    }

    fn invite(self: *App, call_id: Text, comptime media: Text) !void {
        try self.say("m.call.invite", call_id, "\"lifetime\":90000,\"offer\":{\"type\":\"offer\",\"sdp\":\"v=0 fake offer 1 " ++ media ++ "\"}");
        try self.reach(.incoming_ringing);
    }

    fn reach(self: *App, state: DirectCall.State) !void {
        for (0..4000) |_| {
            self.t().settle(0.05);
            if (self.calls().call.state == state) return self.base.frame();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("the call is {t}\n", .{self.calls().call.state});
        return error.WrongState;
    }

    /// Takes the call that rings, and connects it.
    fn take(self: *App, call_id: Text, label: Text) !void {
        try press(self.t(), label);
        try self.say("m.call.candidates", call_id, candidates);
        try self.reach(.active);
    }

    /// Calls bob, who answers.
    fn place(self: *App, label: Text) !void {
        try press(self.t(), label);
        try self.reach(.outgoing_ringing);
        const id = try std.testing.allocator.dupe(u8, self.calls().call.call_id);
        defer std.testing.allocator.free(id);
        try self.say("m.call.answer", id, if (self.calls().call.video) video_answer else answer);
        try self.say("m.call.candidates", id, candidates);
        try self.reach(.active);
    }

    /// The small picture, or the bar.
    fn mini(self: *App) !ui.Rect {
        var buffer: [128]u8 = undefined;
        return self.rect(try std.fmt.bufPrint(&buffer, "Call with {s}", .{self.calls().title()}));
    }

    fn rect(self: *App, label: Text) !ui.Rect {
        for (self.t().ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) {
            if (self.t().ctx.rects.get(item.id)) |found| return found;
        };
        std.debug.print("no element: {s}\n", .{label});
        return error.MissingElement;
    }

    fn composer(self: *App) ui.Rect {
        return self.t().ctx.rects.get(self.base.state.workspace.composer_id).?;
    }
};

fn overlaps(a: ui.Rect, b: ui.Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

/// Whether a picture that is filled with `shade` is drawn.
fn shows(t: *ui.Tester, shade: u8) bool {
    return for (t.ctx.textures.items) |texture| {
        if (texture.bgra.len > 0 and texture.bgra[0] == shade) break true;
    } else false;
}

test "an incoming call can be silenced, taken, muted and ended" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    var played: std.ArrayList(DirectCall.Ring) = .empty;
    defer played.deinit(std.testing.allocator);
    app.calls().ringtone.hook = .{ .ctx = &played, .play = struct {
        fn call(ctx: ?*anyopaque, ring: DirectCall.Ring) void {
            const list: *std.ArrayList(DirectCall.Ring) = @ptrCast(@alignCast(ctx.?));
            list.append(std.testing.allocator, ring) catch unreachable;
        }
    }.call };
    // Nothing is opened before anybody calls.
    try expectEqual(0, app.fake.log.items.len);

    try app.invite("one", "microphone");
    for ([_]Text{ "Incoming voice call", bob, "Accept", "Decline" }) |text| try expect(t.hasText(text));
    try expect(!t.hasText("Accept video") and !t.hasText("Audio only") and has(t, "Silence"));
    try expect(!app.fake.isCapturing());
    try press(t, "Silence");
    try expect(!has(t, "Silence") and t.hasText("Accept"));
    try std.testing.expectEqualSlices(DirectCall.Ring, &.{ .incoming, .none }, played.items);

    try app.take("one", "Accept");
    try expect(!t.hasText("Accept") and has(t, "End the call"));
    const session = &app.fake.session.?;
    try expect(session.microphone and !session.camera);
    try press(t, "Turn the microphone off");
    try expect(!session.microphone and has(t, "Turn the microphone on"));
    // The keys do the same, also over a dialog.
    for ([_]bool{ true, false }) |is_on| {
        app.base.state.workspace.settings.is_open = !is_on;
        _ = t.shortcut(.{ .key = 'm', .cmd = true, .shift = true });
        try expectEqual(is_on, session.microphone);
    }
    app.base.state.workspace.settings.is_open = false;
    try press(t, "Hold the call");
    try app.reach(.held);
    try expect(session.held and t.hasText("On hold"));
    try press(t, "Resume the call");
    try expect(!session.held and !session.microphone and app.calls().call.muted);

    try press(t, "End the call");
    try expect(app.fake.session == null and !has(t, "End the call"));
    try app.base.waitRequests("/send/m.call.hangup/", 1);
    try expectEqual(1, app.base.hub.count("/send/m.call.answer/"));
    // The composer is there again, and the timeline says what happened.
    try app.base.waitText("Voice call: Ended, 0:00");
}

test "the call stays on over other rooms, beside the composer and below dialogs" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    try app.place("Start a video call");
    try expect(app.fake.session.?.camera);
    try expect(app.fake.receive(.camera, 32, 18, 90) and app.fake.capture(.camera, 32, 18, 40));
    app.base.frame();
    try expect(shows(t, 90) and shows(t, 40));

    // Escape goes back to the chat and not out of the call.
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.base.frame();
    app.base.frame();
    _ = try app.mini();
    try expect(shows(t, 90) and !shows(t, 40));
    try expect(!overlaps(try app.mini(), app.composer()));

    try app.base.open(relations.other);
    app.base.frame();
    _ = try app.mini();
    try expect(app.calls().call.state == .active and app.fake.isCapturing());
    try expect(app.fake.receive(.camera, 32, 18, 91));
    app.base.frame();
    try expect(shows(t, 91) and !shows(t, 90));

    // Not even the hand gets it over the composer, also not once that grows.
    const from = try app.mini();
    t.drag(from.x + 40, from.y + 30, 5, 715);
    app.base.frame();
    const moved = try app.mini();
    try expect(moved.x < from.x and moved.y > from.y and !overlaps(moved, app.composer()));
    app.base.draft(relations.other).set("one\ntwo\nthree\nfour\nfive");
    app.base.frame();
    app.base.frame();
    try expect(!overlaps(try app.mini(), app.composer()));

    // A dialog is over it: what is there cannot be clicked, and Tab does not reach it.
    app.base.state.workspace.settings.is_open = true;
    app.base.frame();
    const end = try app.rect("End the call");
    t.click(end.x + end.w / 2, end.y + end.h / 2);
    app.base.frame();
    try expect(app.calls().call.state == .active);
    app.base.state.workspace.settings.is_open = false;
    app.base.frame();

    // The other pages keep it too.
    app.base.state.workspace.main_view = .search;
    app.base.frame();
    _ = try app.mini();
    app.base.state.workspace.main_view = .timeline;
    app.base.frame();
    try press(t, "Open the call");
    try expect(has(t, "Back to the chat (Escape)"));
    try press(t, "End the call");
    try expect(t.ctx.textures.items.len == 0 and !app.fake.hasPixels());
}

test "a voice call has a bar in the other rooms, and keeps recordings and clips away" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    const ws = &app.base.state.workspace;
    try press(t, "Record a voice message");
    try expect(ws.voices.recorder != null);
    try app.place("Start a voice call");
    try expect(!app.fake.session.?.camera);
    // The microphone has one owner.
    try expect(ws.voices.recorder == null or ws.voices.finishing);
    try press(t, "Back to the chat (Escape)");
    try app.base.open(relations.other);
    app.base.frame();
    const bar = try app.mini();
    // Docked inside the sidebar near the bottom user bar, never overlapping the composer.
    try expect(bar.y > t.ctx.size.h / 2 and bar.x < t.ctx.size.w / 2 and !overlaps(bar, app.composer()));
    for (0..4000) |_| {
        app.base.frame();
        if (ws.voices.recorder == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try press(t, "Record a voice message");
    try expect(ws.voices.recorder == null and t.hasText("Not possible during a call."));
    try expect(ws.playback.is_blocked and !ws.voices.toggle(room, ""));
    // One call at a time.
    try app.base.open(room);
    try expect(!has(t, "Start a voice call"));

    try app.say("m.call.hangup", app.calls().call.call_id, "\"reason\":\"user_hangup\"");
    try app.base.waitText("The call ended.");
    try expect(!app.fake.isCapturing());
    try press(t, "Close");
    try expect(!t.hasText("The call ended.") and !ws.playback.is_blocked);
}

test "without a camera the call goes on, a lost device is told, and a shared screen ends at once" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    app.fake.faults.denied = .initOne(.camera);
    try app.place("Start a video call");
    try expect(t.hasText("The system does not let Zatrix use the camera."));
    try expect(has(t, "Turn the camera on") and app.fake.session.?.microphone);

    try press(t, "Choose devices");
    try press(t, "Headset microphone");
    try expectEqualStrings("mic-2", app.fake.selected.get(.microphone).?);
    try expectEqualStrings("mic-2", app.base.state.workspace.settings.calls.microphone.text());
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.base.frame();
    app.fake.unplug(.microphone, "mic-2");
    app.base.frame();
    try expect(t.hasText("The microphone was disconnected. Zatrix uses another one."));
    try expectEqualStrings("", app.fake.selected.get(.microphone).?);
    try expect(app.calls().call.state == .active);

    try press(t, "Share the screen");
    try expect(app.fake.capture(.screen, 64, 36, 55));
    app.base.frame();
    try expect(shows(t, 55));
    try press(t, "Stop sharing the screen");
    try expect(!shows(t, 55) and app.fake.trackOf(.screen, true) == null);
}

test "a notification of a call names nobody unless the user wants that, and goes with it" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    t.ctx.input.window_active = false;
    const title = for (app.base.state.workspace.worker.rooms.items) |known| {
        if (std.mem.eql(u8, known.id, room)) break try std.testing.allocator.dupe(u8, known.title);
    } else return error.MissingRoom;
    defer std.testing.allocator.free(title);
    const wants = [_]struct { mode: usize, summary: Text, body: Text }{
        .{ .mode = 0, .summary = "Zatrix", .body = "Incoming call" },
        .{ .mode = 2, .summary = title, .body = "Incoming video call from " ++ bob },
    };
    for (wants, 1..) |want, n| {
        app.base.state.workspace.settings.notification_mode = want.mode;
        const id = if (n == 1) "n1" else "n2";
        try app.invite(id, "microphone camera\\r\\nm=video");
        for (0..4000) |_| {
            app.base.frame();
            if (app.notes.shown.items.len == n and !app.base.state.workspace.notifications.isBusy()) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.Timeout;
        try expectEqual(n, app.notes.shown.items.len);
        const note = app.notes.shown.items[n - 1];
        try expectEqualStrings(want.summary, note.summary);
        try expectEqualStrings(want.body, note.body);
        try expect(note.sound);
        try app.say("m.call.hangup", id, "\"reason\":\"user_hangup\"");
        try app.reach(.idle);
        for (0..4000) |_| {
            app.base.frame();
            if (app.notes.closed.items.len == n) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.Timeout;
        try expectEqual(n, app.notes.closed.items.len);
    }
    t.ctx.input.window_active = true;
    try app.base.waitText("Video call: Missed");
    try app.base.click("Call back");
    try app.reach(.outgoing_ringing);
    try expect(app.calls().call.video);
}

test "signing out stops the capture at once, tells the peer, and hears nothing more" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    try app.place("Start a video call");
    try expect(app.fake.capture(.camera, 32, 18, 40) and app.fake.receive(.camera, 32, 18, 90));
    app.base.frame();
    try press(t, "Back to the chat (Escape)");
    const state = &app.base.state;
    state.workspace.sign_out.scope = .account;
    app.base.frame();
    const old = app.fake.session.?.id;
    // Only the frame of the click, so nothing that runs beside it had time.
    for (0..4000) |_| {
        if (!t.hasText("Still checking your devices and your key backup…")) break;
        app.base.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try t.clickText(if (t.hasText("Sign out anyway")) "Sign out anyway" else "Sign out");
    try expect(!app.fake.isCapturing() and !app.fake.hasPixels() and app.fake.is_closed);
    try expect(app.calls().engine == null and app.calls().tracks.items.len == 0);
    try expect(!shows(t, 40) and !shows(t, 90));
    app.fake.is_closed = false;
    app.fake.emit(.{ .connection = .{ .session = old, .state = .connected } });
    for (0..4000) |_| {
        t.settle(0.05);
        if (state.session == null and state.pending == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expect(state.session == null and state.leaving == null);
    try expectEqual(1, app.base.hub.count("/send/m.call.hangup/"));
    try expectEqual(1, app.base.hub.count("/logout"));
    try expectEqual(.idle, app.calls().call.state);
    // The next session has calls, and none of the old numbers.
    try expect(app.calls().opener != null and app.calls().call.session >= old);
}

test "signing out does not wait for a server that is slow with the hangup" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    try app.place("Start a voice call");
    const state = &app.base.state;
    const calls = app.calls();
    calls.test_now_ms = calls.nowMs();
    calls.sends.append(std.heap.c_allocator, .{ .id = 999_999, .session = calls.call.session, .is_critical = false }) catch unreachable;
    state.workspace.sign_out.scope = .device;
    app.base.frame();
    for (0..4000) |_| {
        if (!app.t().hasText("Still checking your devices and your key backup…")) break;
        app.base.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try app.t().clickText(if (app.t().hasText("Sign out anyway")) "Sign out anyway" else "Sign out");
    try expect(state.leaving != null and app.t().hasText("Signing out…"));
    app.base.frame();
    try expect(state.leaving != null);
    calls.test_now_ms.? += Controller.leave_ms;
    app.base.frame();
    try expect(state.leaving == null);
}

test "a quiet app has no engine, no deadline and nothing to redraw" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const calls = app.calls();
    for (0..50) |_| app.base.frame();
    try expect(calls.engine == null and calls.nextDeadline() == null and app.fake.log.items.len == 0);
    try app.place("Start a video call");
    // Only what the call still has to send could be due.
    for (0..1000) |_| {
        if (calls.nextDeadline() == null) break;
        app.base.frame();
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.Timeout;
    try expectEqual(null, calls.nextDeadline());
    const asked = app.fake.log.items.len;
    for (0..50) |_| {
        calls.poll();
        try expect(!calls.is_dirty);
    }
    try expectEqual(asked, app.fake.log.items.len);
}

test "the settings show the devices, and the preview only runs while it is asked for and seen" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    t.resize(1040, 1500);
    const settings = &app.base.state.workspace.settings;
    settings.is_open = true;
    settings.tab = .calls;
    app.base.frame();
    app.base.frame();
    try expect(has(t, "Built-in camera") and !app.fake.isCapturing());
    const found = app.fake.count(.enumerate);
    try press(t, "Refresh devices");
    try expect(app.fake.count(.enumerate) == found + 1 and has(t, "Built-in camera") and !app.fake.isCapturing());
    try press(t, "Headset");
    try expectEqualStrings("speaker-2", app.fake.selected.get(.speaker).?);
    try press(t, "Test microphone and camera");
    try expect(app.fake.previewing and app.fake.capture(.camera, 32, 18, 33));
    app.base.frame();
    try expect(shows(t, 33) and app.calls().level == 40);
    for (t.ctx.a11y_items.items) |item| {
        if (std.mem.eql(u8, item.label, "Microphone level")) try expectEqual(40, item.progress_percent.?);
    }
    settings.tab = .privacy;
    app.base.frame();
    try expect(!app.fake.isCapturing() and !shows(t, 33) and !app.fake.hasPixels());

    // The results of a search hide the preview and the button that ends it.
    settings.tab = .calls;
    app.base.frame();
    try press(t, "Test microphone and camera");
    try expect(app.fake.previewing);
    settings.query.set("clock");
    app.base.frame();
    try expect(!app.fake.previewing and !app.fake.isCapturing());
    settings.query.set("");

    settings.tab = .calls;
    app.base.frame();
    for ([_]Text{ "Open voice rooms in call view instead of chat", "Start video calls with the camera off", "Ring for incoming calls", "Always use a relay" }) |label| try press(t, label);
    try expect(settings.calls.open_voice_view and settings.calls.camera_off and !settings.calls.ringtone and settings.calls.relay_only);
    settings.is_open = false;
    app.base.frame();
    // The choices count for the next call: a relay is missing, so it fails and says why.
    try press(t, "Start a video call");
    try app.base.waitText("Your homeserver offers no relay, and your settings allow no other way.");
    try expect(t.hasText("The connection failed.") and app.fake.count(.open_peer) == 0);
    try expectEqual(0, app.base.hub.count("/send/m.call"));
    try press(t, "Close");
    settings.calls.relay_only = false;
    try app.place("Start a video call");
    try expect(!app.fake.session.?.camera and app.fake.session.?.video);
}

test "the choices for calls are kept, and a damaged one costs only itself" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var preferences: Preferences = .{};
    var choices = preferences.load(io, root);
    try expect(choices.app.calls.ringtone and !choices.app.calls.camera_off and !choices.app.calls.relay_only);
    choices.app.calls.choose(.microphone, "alsa:\"hw\"");
    choices.app.calls.relay_only = true;
    choices.app.calls.open_voice_view = true;
    try expectEqual(.waiting, preferences.step(io, root, choices));
    try expectEqual(.saved, preferences.step(io, root, choices));
    var again: Preferences = .{};
    try expect(std.meta.eql(choices, again.load(io, root)));

    try tmp.dir.writeFile(io, .{ .sub_path = "zatrix/settings.json", .data = "{\"app\":{\"calls\":{\"camera\":7,\"speaker\":\"" ++ @as([300]u8, @splat('x')) ++ "\",\"relay_only\":true}}}" });
    const damaged = again.load(io, root).app.calls;
    try expect(damaged.relay_only and damaged.camera.len == 0 and damaged.speaker.len == 0);
}

test "a room of two that is no direct chat takes calls both ways" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    try app.base.open(relations.other);
    for (app.base.state.workspace.worker.rooms.items) |item| if (std.mem.eql(u8, item.id, relations.other)) try expectEqual(null, item.direct_user);
    app.base.frame();
    try expect(has(app.t(), "Start a video call") and !has(app.t(), "Join"));
    try press(app.t(), "Start a voice call");
    try app.reach(.outgoing_ringing);
    try expectEqualStrings(relations.other, app.calls().call.room_id);
    app.calls().hangup();
    app.base.frame();
    try app.base.hub.receive(relations.other, bob, "m.call.invite", "{\"call_id\":\"in\",\"version\":\"1\",\"party_id\":\"BOB\",\"lifetime\":90000,\"offer\":{\"type\":\"offer\",\"sdp\":\"v=0 fake offer 1 microphone\"}}");
    try app.reach(.incoming_ringing);
    try expect(app.t().hasText("Accept"));
}

test "no call is offered without an engine, or to nobody" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    const alone = "!alone:matrix.test";
    try rtc_rooms.addRoom(&app.base, alone, false, "{\"room_version\":\"11\"}", "{\"name\":\"Alone\"}");
    try app.base.waitText("Alone");
    try app.base.open(alone);
    app.base.frame();
    try expect(!has(t, "Start a voice call") and !has(t, "Start a video call"));
    try app.base.open(room);
    app.calls().opener = null;
    app.base.frame();
    try expect(!has(t, "Start a voice call"));
    // It would ring for something that nobody can take.
    try app.say("m.call.invite", "none", "\"lifetime\":90000,\"offer\":{\"type\":\"offer\",\"sdp\":\"v=0\"}");
    try app.base.waitText("Voice call: Missed");
    try expect(!t.hasText("Accept"));
    app.base.state.workspace.settings.is_open = true;
    app.base.state.workspace.settings.tab = .calls;
    app.base.frame();
    try expect(t.containsText("Calls need the media component"));
}

test "every size and theme has the whole banner, the end of the call and its name for screen readers" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    const sizes = [_][2]f32{ .{ 375, 640 }, .{ 700, 600 }, .{ 1040, 720 }, .{ 1440, 900 } };
    var ids: [12][3]u8 = undefined;
    var n: usize = 0;
    for (0..design.presets.len) |preset| for (sizes) |size| {
        app.base.state.gallery.preset = preset;
        // A narrow window has the list or the room.
        app.base.state.workspace.show_room = true;
        t.resize(size[0], size[1]);
        const window: ui.Rect = .{ .w = size[0], .h = size[1] };
        const id = try std.fmt.bufPrint(&ids[n], "r{d:0>2}", .{n});
        n += 1;
        try app.invite(id, "microphone camera\\r\\nm=video");
        for ([_]Text{ "Audio only", "Accept video", "Decline" }) |label| try inside(window, t.findText(label).?);
        try inside(window, try app.rect("Silence"));
        try app.take(id, "Accept video");
        try expect(app.fake.receive(.camera, 32, 18, 90) and app.fake.capture(.camera, 32, 18, 40));
        app.base.frame();
        try expect(shows(t, 90) and shows(t, 40));
        for ([_]Text{ "Turn the microphone off", "Turn the camera off", "Share the screen", "Hold the call", "Choose devices", "End the call" }) |label| {
            const box = try app.rect(label);
            try inside(window, box);
            try expect(box.w >= 44 and box.h >= 44);
        }
        for (t.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, "End the call")) try expect(item.role == .button and item.enabled and t.ctx.wasFocusable(item.id));
        }
        try press(t, "Back to the chat (Escape)");
        app.base.frame();
        const mini = try app.mini();
        try inside(window, mini);
        try expect(!overlaps(mini, app.composer()));
        try inside(window, try app.rect("End the call"));
        try press(t, "End the call");
        try expect(app.calls().call.state == .ended or app.calls().call.state == .idle);
        try app.reach(.idle);
    };
}

fn inside(window: ui.Rect, box: ui.Rect) !void {
    if (box.x >= 0 and box.y >= 0 and box.x + box.w <= window.w + 0.5 and box.y + box.h <= window.h + 0.5) return;
    std.debug.print("{any} is not in {any}\n", .{ box, window });
    return error.OutOfWindow;
}

test "a ringtone starts loud, and stays silent when the user wants it so" {
    var tone: Ringtone = .{};
    tone.set(.incoming);
    try expect(tone.isAudible());
    tone.silence();
    try expect(!tone.isAudible());
    tone.set(.none);
    tone.set(.incoming);
    try expect(tone.isAudible());
    tone.enabled = false;
    tone.settle();
    try expectEqual(.none, tone.playing);
}

test "a direct call and the call of a room never have the engine at the same time" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const t = app.t();
    const ws = &app.base.state.workspace;
    const standup = "!standup:matrix.test";
    {
        const hub = &app.base.hub;
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        try hub.rooms.append(hub.arena.allocator(), .{ .id = standup, .encrypted = false, .members = &.{alice} });
    }
    try app.base.hub.setState(standup, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"org.matrix.msc3401.call\"}");
    try app.base.hub.setState(standup, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.base.hub.setState(standup, "m.room.name", "", alice, "{\"name\":\"Standup\"}");
    try app.base.waitText("Standup");

    // A direct call runs: the room says so, and takes nothing.
    try app.place("Start a voice call");
    try press(t, "Back to the chat (Escape)");
    ws.settings.calls.open_voice_view = true;
    try app.base.open(standup);
    app.base.frame();
    try expect(t.containsText("End the call with") and !has(t, "Join"));
    try expect(!ws.calls.is_lent and app.calls().call.state == .active);
    app.calls().hangup();
    app.base.frame();
    app.base.frame();
    try expect(has(t, "Join") and ws.calls.is_lent);

    // It rings over the lobby, which gives way.
    try app.invite("one", "microphone");
    try expect(ws.calls.is_lent and ws.calls.call.isRinging());
    try app.take("one", "Accept");
    try expect(!ws.calls.is_lent and app.fake.session.?.microphone and ws.rtc.?.session.machine.state == .idle);
    app.calls().hangup();
    app.base.frame();
    app.base.frame();
    try expect(ws.calls.is_lent);

    // A call that runs has to be left by the user.
    ws.rtc.?.session.machine.state = .connected;
    try app.invite("two", "microphone");
    try expect(!t.hasText("Accept") and t.hasText("Decline") and t.containsText("Leave the call in Standup first."));
    app.calls().accept(false);
    app.base.frame();
    try expect(app.calls().call.state == .incoming_ringing and ws.rtc.?.session.machine.state == .connected);
    ws.rtc.?.session.machine.state = .preview;
}
