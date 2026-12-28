//! Sign-in with a QR code between two devices that meet on the loopback homeserver. `Pair` is the user
//! and the UI threads of both devices.
const std = @import("std");
const matrix = @import("matrix");
const QrLogin = @import("client/QrLogin.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const MessageText = @import("ui/MessageText.zig");
const QrPage = @import("ui/QrLogin.zig");
const design = @import("design.zig");
const ui = @import("nanoui").ui;
const encryption = @import("encryption_test.zig");
const gpa = std.heap.c_allocator;
const zeroing_gpa = @import("session.zig").zeroing_gpa;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const quick: QrLogin.Options = .{ .second = .fromMilliseconds(10), .timeout = .{ .duration = .{ .raw = .fromSeconds(40), .clock = .awake } } };
const keys: QrLogin.Secrets = .{ .master_key = "synthetic-master", .self_signing_key = "synthetic-self", .user_signing_key = "synthetic-user", .backup = .{ .algorithm = "m.synthetic", .key = "synthetic-backup", .version = "7" } };

const Pair = struct {
    hub: TestHomeserver,
    url_buf: [64]u8 = undefined,
    url: Text = "",
    new: QrLogin.Progress = .{},
    existing: QrLogin.Progress = .{},
    /// What the server says about the new device, one answer after the other. The last one stays.
    answers: []const ?bool = &.{ false, true },
    asked: usize = 0,
    has_keys: bool = true,
    /// What the user does on the page.
    decision: @FieldType(TestHomeserver.DeviceLogin, "state") = .allowed,
    mistypes: bool = false,
    /// The server forgets the rendezvous while the user is on the page.
    expires: bool = false,
    /// Who presses Cancel instead of going to the page.
    canceler: ?enum { new, existing } = null,
    /// The server stops answering before that.
    stalls: bool = false,

    signed_in: QrLogin.Error!QrLogin.Outcome = error.Canceled,
    linked: QrLogin.Error!?Text = error.Canceled,

    fn start(self: *Pair) !void {
        self.* = .{ .hub = undefined };
        try self.hub.start(&.{});
        try self.hub.register(alice, "OLD");
        try self.hub.enableOAuth();
        self.url = try self.hub.server.baseUrl(&self.url_buf);
    }

    fn deinit(self: *Pair) void {
        if (self.signed_in) |*outcome| if (outcome.* == .signed_in) {
            outcome.signed_in.session.deinit(gpa);
            outcome.signed_in.oauth.deinit(gpa);
            if (outcome.signed_in.secrets) |*secrets| secrets.deinit();
        } else {} else |_| {}
        self.new.deinit();
        self.existing.deinit();
        self.hub.deinit();
    }

    fn signIn(self: *Pair, how: QrLogin.Start, done: *std.atomic.Value(bool)) void {
        defer done.store(true, .release);
        var client: matrix.HttpClient = .init(gpa, io);
        defer client.deinit();
        self.signed_in = QrLogin.signIn(&client, io, how, &self.new, quick);
    }

    fn link(self: *Pair, how: QrLogin.Start, done: *std.atomic.Value(bool)) void {
        defer done.store(true, .release);
        var client: matrix.HttpClient = .init(gpa, io);
        defer client.deinit();
        self.linked = QrLogin.link(&client, io, self.url, alice, how, &self.existing, quick);
    }

    /// Runs both sides until they end.
    fn run(self: *Pair, new_shows: bool) !void {
        var new_done: std.atomic.Value(bool) = .init(false);
        var existing_done: std.atomic.Value(bool) = .init(false);
        const shower = if (new_shows) &self.new else &self.existing;
        const scanner = if (new_shows) &self.existing else &self.new;
        var showing = if (new_shows) try io.concurrent(signIn, .{ self, .{ .show = self.url }, &new_done }) else try io.concurrent(link, .{ self, .{ .show = self.url }, &existing_done });
        defer showing.cancel(io);
        for (0..4000) |_| {
            if (shower.step.load(.acquire) == .show_code) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.NoCode;
        var scanning = if (new_shows) try io.concurrent(link, .{ self, .{ .scan = shower.code }, &existing_done }) else try io.concurrent(signIn, .{ self, .{ .scan = shower.code }, &new_done });
        defer scanning.cancel(io);

        var is_decided = false;
        for (0..8000) |_| {
            if (new_done.load(.acquire) and existing_done.load(.acquire)) return;
            if (shower.step.load(.acquire) == .enter_digits and @backingInt(scanner.step.load(.acquire)) >= @backingInt(QrLogin.Step.show_digits)) {
                var digits = scanner.digits;
                if (self.mistypes) digits[1] = if (digits[1] == '9') '0' else digits[1] + 1;
                shower.enterDigits(io, digits);
            }
            switch (self.existing.question.load(.acquire)) {
                .none => {},
                .device_exists => {
                    try expectEqual(10, self.existing.device_id.len);
                    // Nothing opens before the first answer.
                    if (self.asked == 0) try expectEqual(0, self.existing.page.len);
                    const answer = self.answers[@min(self.asked, self.answers.len - 1)];
                    self.asked += 1;
                    self.existing.answerExists(io, answer);
                },
                .secrets => self.existing.answerSecrets(io, if (self.has_keys) keys else null),
            }
            if (!is_decided and self.existing.step.load(.acquire) == .approve and self.new.step.load(.acquire) == .approve) {
                is_decided = true;
                try expectEqualStrings(TestHomeserver.link_page ++ "?code=" ++ TestHomeserver.user_code, self.existing.page);
                try expectEqualStrings(TestHomeserver.user_code, self.new.user_code);
                if (self.expires) {
                    self.hub.mutex.lockUncancelable(io);
                    defer self.hub.mutex.unlock(io);
                    self.hub.rendezvous = null;
                }
                const is_new = self.canceler orelse {
                    self.hub.decide(self.decision);
                    continue;
                } == .new;
                if (self.stalls) {
                    self.hub.hold_target = "/rendezvous/";
                    self.hub.hold_request.store(true, .release);
                }
                defer self.hub.hold_request.store(false, .release);
                const before = std.Io.Clock.awake.now(io);
                if (is_new == new_shows) showing.cancel(io) else scanning.cancel(io);
                // This holds up the window.
                try expect(before.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 3000);
                if (self.stalls) return;
            }
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }

    fn expectLinked(self: *Pair) !void {
        if (try self.linked) |failure| {
            std.debug.print("not linked: {s}\n", .{failure});
            return error.NotLinked;
        }
    }

    fn expectFailures(self: *Pair, new: ?Text, existing: ?Text) !void {
        if (new) |text| try expectEqualStrings(text, (try self.signed_in).failure);
        if (existing) |text| try expectEqualStrings(text, (try self.linked).?);
    }
};

test "either device shows the code, and the new one ends up signed in with the keys" {
    for ([_]bool{ true, false }) |new_shows| {
        var pair: Pair = undefined;
        try pair.start();
        defer pair.deinit();
        // It answers late that the device is there.
        pair.answers = &.{ false, false, true };
        pair.hub.slow_downs = 1;
        try pair.run(new_shows);
        try pair.expectLinked();
        const got = &(try pair.signed_in).signed_in;
        try expectEqualStrings(alice, got.session.user_id);
        try expectEqualStrings(pair.existing.device_id, got.session.device_id.?);
        try expect(got.session.refresh_token != null);
        try expectEqualStrings("synthetic-client", got.oauth.client_id);
        const secrets = got.secrets.?.value;
        try expectEqualStrings(keys.master_key, secrets.master_key);
        try expectEqualStrings(keys.backup.?.key, secrets.backup.?.key);
        try expectEqual(3, pair.asked);
        // The server sees neither the keys nor who meets there, and nothing of it stays.
        for ([_]Text{ keys.master_key, keys.self_signing_key, keys.user_signing_key, keys.backup.?.key }) |secret| try pair.hub.expectNeverReceived(secret);
        try expectEqual(null, pair.hub.rendezvous);
        try expectEqual(1, pair.hub.count("DELETE /rendezvous/"));
    }
}

test "a device that exists or that nobody knows of ends the login before the page opens" {
    for ([_]bool{ true, false }) |new_shows| for ([_]?bool{ true, null }) |answer| {
        var pair: Pair = undefined;
        try pair.start();
        defer pair.deinit();
        pair.answers = &.{answer};
        try pair.run(new_shows);
        const known = "The server knows the new device already. Try again with a new code.";
        try pair.expectFailures(
            if (answer != null) known else "The connection to the other device was lost. Try again with a new code.",
            if (answer != null) known else "The server did not say if it knows the new device. Nothing was given to it. Try again.",
        );
        try expectEqual(1, pair.asked);
        try expectEqual(0, pair.existing.page.len);
        try expectEqual(0, pair.hub.count("/oauth/token"));
    };
}

test "a new device that the server does not have, or cannot name, gets no keys" {
    for ([_]?bool{ false, null }) |answer| {
        var pair: Pair = undefined;
        try pair.start();
        defer pair.deinit();
        pair.answers = &.{ false, answer };
        try pair.run(true);
        try pair.expectFailures(null, if (answer != null)
            "The server does not know the new device. Try again with a new code."
        else
            "The server did not say if it knows the new device. Nothing was given to it. Try again.");
        // It is told `false` ten times, and never asked for the keys.
        try expectEqual(@as(usize, if (answer != null) 11 else 2), pair.asked);
        try expectEqual(null, pair.existing.secrets);
        // It still is signed in, and can be verified in another way.
        try expectEqual(null, (try pair.signed_in).signed_in.secrets);
    }
}

test "wrong digits, a refusal on the page and missing keys end the login on both sides" {
    {
        var pair: Pair = undefined;
        try pair.start();
        defer pair.deinit();
        pair.mistypes = true;
        try pair.run(false);
        try pair.expectFailures(
            "The connection to the other device was lost. Try again with a new code.",
            "These are not the digits of the device that scanned the code. If they were typed right, somebody else scanned it. Try again with a new code.",
        );
        try expectEqual(0, pair.asked);
    }
    {
        var pair: Pair = undefined;
        try pair.start();
        defer pair.deinit();
        pair.decision = .denied;
        try pair.run(true);
        try pair.expectFailures("The sign-in was refused.", "The sign-in was refused.");
        try expectEqual(1, pair.asked);
    }
    {
        var pair: Pair = undefined;
        try pair.start();
        defer pair.deinit();
        pair.has_keys = false;
        try pair.run(true);
        try pair.expectFailures(null, "The new device is signed in, but this one could not give it the keys. Verify it instead.");
        try expectEqual(null, (try pair.signed_in).signed_in.secrets);
    }
}

test "a sign-in that was approved holds without the rendezvous, only the keys are missing" {
    var pair: Pair = undefined;
    try pair.start();
    defer pair.deinit();
    pair.expires = true;
    try pair.run(true);
    try pair.expectFailures(null, "The connection to the other device was lost. Try again with a new code.");
    try expectEqual(null, (try pair.signed_in).signed_in.secrets);
    try expectEqual(null, pair.existing.secrets);
}

test "a side that cancels tells the other one" {
    for ([_]@typeInfo(@FieldType(Pair, "canceler")).optional.child{ .new, .existing }) |canceler| {
        var pair: Pair = undefined;
        try pair.start();
        defer pair.deinit();
        pair.canceler = canceler;
        try pair.run(true);
        const told = "The sign-in was canceled on the other device.";
        if (canceler == .new) {
            try std.testing.expectError(error.Canceled, pair.signed_in);
            try pair.expectFailures(null, told);
        } else {
            try std.testing.expectError(error.Canceled, pair.linked);
            try pair.expectFailures(told, null);
        }
    }
}

test "a canceled login does not wait long for a server that is stuck" {
    var pair: Pair = undefined;
    try pair.start();
    defer pair.deinit();
    pair.canceler = .existing;
    pair.stalls = true;
    try pair.run(true);
}

test "a user ID without a server name does not end the link in a crash" {
    var client: matrix.HttpClient = .init(gpa, io);
    defer client.deinit();
    for ([_]Text{ "", "synthetic", "@synthetic:" }) |user_id| {
        var progress: QrLogin.Progress = .{};
        defer progress.deinit();
        try expectEqualStrings(
            "This is not a code to sign in with. Take the one that the other device shows right now.",
            (try QrLogin.link(&client, io, "https://matrix.test", user_id, .{ .scan = "MATRIX synthetic" }, &progress, quick)).?,
        );
    }
}

test "a code that is none, or of the wrong side, and a server without the grant are refused" {
    var pair: Pair = undefined;
    try pair.start();
    defer pair.deinit();
    var client: matrix.HttpClient = .init(gpa, io);
    defer client.deinit();
    const of_new: matrix.qr_login.QrData = .{ .public_key = @splat(9), .rendezvous_url = "https://matrix.test/meet", .intent = .login };
    const of_existing: matrix.qr_login.QrData = .{ .public_key = @splat(9), .rendezvous_url = "https://matrix.test/meet", .intent = .{ .reciprocate = "matrix.test" } };
    const codes = [_][]u8{ try of_new.encode(gpa), try of_existing.encode(gpa) };
    defer for (codes) |code| gpa.free(code);

    const Case = struct { Text, Text, Text };
    for ([_]Case{
        .{ "MATRIX synthetic", "This is not a code to sign in with. Take the one that the other device shows right now.", "This is not a code to sign in with. Take the one that the other device shows right now." },
        .{ codes[0], "The device with this code is not signed in either. Show a code on a device that is.", "" },
        .{ codes[1], "", "The device with this code is signed in already. Show a code on the new device." },
    }) |case| {
        var progress: QrLogin.Progress = .{};
        defer progress.deinit();
        if (case[1].len > 0) try expectEqualStrings(case[1], (try QrLogin.signIn(&client, io, .{ .scan = case[0] }, &progress, quick)).failure);
        if (case[2].len > 0) try expectEqualStrings(case[2], (try QrLogin.link(&client, io, pair.url, alice, .{ .scan = case[0] }, &progress, quick)).?);
    }
    pair.hub.auth_metadata = null;
    var progress: QrLogin.Progress = .{};
    defer progress.deinit();
    try expectEqualStrings("This server does not support sign-in with a QR code.", (try QrLogin.signIn(&client, io, .{ .show = pair.url }, &progress, quick)).failure);
    try expectEqual(0, pair.hub.count("rendezvous"));
}

var page_hub: *TestHomeserver = undefined;
var page_buf: [256]u8 = undefined;
var page: Text = "";

/// The user approves at once.
fn approve(url: Text) bool {
    @memcpy(page_buf[0..url.len], url);
    page = page_buf[0..url.len];
    page_hub.decide(.allowed);
    return true;
}

test "a signed-in device links a new one, which then has the identity and the key backup" {
    try encryption.skipWithoutCrypto();
    const before = MessageText.open_url;
    defer MessageText.open_url = before;
    MessageText.open_url = approve;
    for ([_]bool{ false, true }) |new_shows| {
        var hub: TestHomeserver = undefined;
        try encryption.startHub(&hub);
        defer hub.deinit();
        page_hub = &hub;
        try hub.enableOAuth();
        var a: encryption.Device = undefined;
        try a.start(&hub, 0);
        defer a.deinit();
        a.openDevices();
        try a.waitText("Other devices (1)");
        // Without the identity there is nothing to give.
        try expect(!a.tester.hasText("Link a new device…"));
        gpa.free(try a.setUpAll());
        a.openDevices();
        try a.click("Link a new device…");
        try expect(a.tester.containsText("Nobody else ever needs a code from you."));

        var new: encryption.Device = undefined;
        try new.launch(&hub);
        defer new.deinit();
        try new.tester.clickText("QR sign-in");
        new.frame();
        const shower = if (new_shows) &new else &a;
        const scanner = if (new_shows) &a else &new;
        try shower.tester.clickText("Show a code");
        try shower.waitText("Copy as text");
        try shower.tester.clickText("Copy as text");
        shower.frame();
        try scanner.tester.clickText("Enter a code…");
        scanner.frame();
        const scanned = if (new_shows) &a.state.workspace.link_device.login else &new.state.qr;
        const shown = if (new_shows) &new.state.qr else &a.state.workspace.link_device.login;
        scanned.entry.text.set(shower.tester.clipboard.items);
        scanner.frame();
        try scanner.tester.clickText("Use code");
        try encryption.waitBoth(shower, scanner, "Enter the two digits that the other device shows. They prove that nobody else scanned the code.");
        try encryption.waitBoth(scanner, shower, "Enter these two digits on the other device:");
        try expect(scanner.tester.hasText(&scanned.progress.digits));
        shown.digits.set(&scanned.progress.digits);
        shower.frame();
        try shower.tester.clickText("Continue");
        try encryption.waitBoth(&a, &new, "The new device is signed in, and it can read your encrypted messages.");
        try expectEqualStrings(TestHomeserver.link_page ++ "?code=" ++ TestHomeserver.user_code, page);
        for (0..4000) |_| {
            if (new.state.session != null) break;
            new.tester.settle(0.02);
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try expect(new.state.message == null and !new.state.is_qr);
        try expectEqualStrings(alice, new.state.session.?.user_id);
        try expectEqualStrings("synthetic-client", new.state.oauth.?.client_id);
        new.openSecurity();
        try new.waitText(encryption.ready);
        try expectEqual(null, new.state.secrets);
        try expectEqual(null, new.state.workspace.setup.received);
        try expectEqual(0, new.state.qr.progress.code.len);

        // The other device trusts it without a verification.
        try a.click("Done");
        try encryption.waitBoth(&a, &new, "3 devices · 1 unverified");
    }
}

const Stage = struct {
    login: QrPage = .{},
    side: QrPage.Side = .new,
    system: design.System = undefined,

    fn draw(self: *Stage, c: *ui.Context) void {
        self.system.apply(c);
        const root = ui.div(c).column().sizeFull().scrollY().p(16).bg(c.theme.background);
        defer root.end();
        self.login.view(c, self.system, io, self.side);
    }
};

fn noBrowser(_: Text) bool {
    return false;
}

test "every step fits a narrow window, in every theme and in both languages" {
    const before = MessageText.open_url;
    defer MessageText.open_url = before;
    MessageText.open_url = noBrowser;
    var stage: Stage = .{ .system = design.presets[0] };
    defer stage.login.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&stage, Stage.draw), .{ .width = 340, .height = 700 });
    defer tester.deinit();
    const progress = &stage.login.progress;
    progress.digits = "42".*;
    progress.user_code = try zeroing_gpa.dupe(u8, "SYNTH-CODE");
    progress.page = try zeroing_gpa.dupe(u8, "https://matrix.test/link");
    progress.code = try zeroing_gpa.dupe(u8, "MATRIX synthetic");
    for (design.presets) |preset| for ([_]@TypeOf(preset.locale){ .en, .it }) |locale| for ([_]QrPage.Side{ .new, .existing }) |side| for (std.enums.values(QrLogin.Step)) |step| {
        stage.system = preset;
        stage.system.locale = locale;
        stage.side = side;
        progress.step.store(step, .release);
        tester.ctx.changed = true;
        tester.settle(0.05);
        var shown: usize = 0;
        for (tester.ctx.nodes.items) |node| if (node.content == .text) {
            const rect = tester.findText(node.content.text.str) orelse continue;
            shown += 1;
            try expect(rect.x >= 0 and rect.x + rect.w <= 340);
        };
        try expect(shown > 0);
        if (step == .show_digits) try expect(tester.hasText("42"));
        if (step == .approve) try expect(tester.hasText(if (side == .new) "SYNTH-CODE" else locale.t("The browser could not be opened.")));
    };
}
