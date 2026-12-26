//! Which devices count as verified, and the three places that rest on it: the devices page of the
//! settings, the question before a sign-out and the verification dialog. The parts are drawn on their
//! own with made up states, in every preset and width. `encryption_test.zig` has the flows between
//! real devices.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const EncryptionSetup = @import("ui/EncryptionSetup.zig");
const Devices = @import("ui/Devices.zig");
const SignOut = @import("ui/SignOut.zig");
const Verification = @import("ui/Verification.zig");
const InspectedDevices = @import("Workspace.zig").InspectedDevices;
const App = @import("moderation_test.zig").App;
const Flow = Inbox.Crypto.Verification;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const key = "AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHHIIIIJJJJKKK";
const grouped = "AAAA BBBB CCCC DDDD EEEE FFFF GGGG HHHH IIII JJJJ KKK";
const sizes = [_][2]f32{ .{ 1100, 900 }, .{ 700, 900 }, .{ 375, 760 } };

fn found(id: Text, name: ?Text, trust: enum { signed, unsigned, local_only, owner_signed, blocked, keyless }) Inbox.Crypto.Device {
    return .{
        .user_id = alice,
        .device_id = id,
        .display_name = name,
        .ed25519 = if (trust == .keyless) null else key,
        .local_trust = switch (trust) {
            .blocked => .blacklisted,
            .local_only => .verified,
            else => .unset,
        },
        .is_verified = trust == .signed or trust == .local_only,
        .is_cross_signing_trusted = trust == .signed,
        .is_cross_signed_by_owner = trust == .signed or trust == .owner_signed,
        .is_deleted = false,
    };
}

const Stage = struct {
    preset: usize = 0,
    page: enum { devices, sign_out, verification } = .devices,
    status: Inbox.Crypto.Status = .ready,
    is_offline: bool = false,
    known: ?InspectedDevices = null,
    setup: EncryptionSetup = .{ .stale = false, .has_identity = true, .holds_identity = true },
    worker: Inbox.Worker = .{},
    devices: Devices = .{},
    sign_out: SignOut = .{},
    verification: Verification = .{},
    /// What the last click asked for.
    asked: Devices.Action = .none,
    choice: SignOut.Choice = .none,
    tester: ui.Tester = undefined,

    fn start(self: *Stage) !void {
        try self.tester.init(std.testing.allocator, .init(self, draw), .{ .width = 1100, .height = 900 });
        self.frame();
    }

    fn deinit(self: *Stage) void {
        self.tester.deinit();
        if (self.known) |*known| known.deinit();
        self.verification.deinit();
        self.setup.deinit();
        self.worker.deinit(io);
    }

    fn draw(self: *Stage, c: *ui.Context) void {
        const sys = design.presets[self.preset];
        sys.apply(c);
        const root = ui.div(c).column().sizeFull().scrollY().p(14).gap(20).bg(c.theme.background);
        defer root.end();
        const devices = if (self.known) |known| known.devices else null;
        switch (self.page) {
            .devices => {
                const asked = self.devices.view(c, sys, .{ .status = self.status, .is_preview = false, .is_offline = self.is_offline, .devices = devices, .device_id = "HERE", .setup = &self.setup });
                if (asked != .none) self.asked = asked;
            },
            .sign_out => if (self.sign_out.scope != null) {
                const choice = self.sign_out.view(c, sys, .{ .status = self.status, .is_offline = self.is_offline, .setup = &self.setup, .devices = devices, .device_id = "HERE" });
                if (choice != .none) self.choice = choice;
            },
            .verification => {
                const env: Verification.Env = .{ .worker = &self.worker, .devices = devices };
                self.verification.banner(c, sys, env);
                if (self.verification.is_open) self.verification.view(c, sys, env);
            },
        }
    }

    fn know(self: *Stage, devices: []const Inbox.Crypto.Device) !void {
        if (self.known) |*known| known.deinit();
        self.known = try .init(alice, devices);
        self.frame();
    }

    fn frame(self: *Stage) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.2);
    }

    fn click(self: *Stage, label: Text) !void {
        self.tester.clickText(label) catch |err| {
            std.debug.print("missing: {s}\n", .{label});
            return err;
        };
        self.frame();
    }

    fn has(self: *Stage, text: Text) !void {
        if (self.tester.hasText(text)) return;
        std.debug.print("missing: {s}\n", .{text});
        return error.MissingText;
    }

    /// The text is in the window, not cut off at its sides.
    fn fits(self: *Stage, text: Text) !void {
        const rect = self.tester.findText(text) orelse {
            std.debug.print("missing: {s}\n", .{text});
            return error.MissingText;
        };
        if (rect.x >= 0 and rect.x + rect.w <= self.tester.ctx.size.w) return;
        std.debug.print("cut off: {s} at {any}\n", .{ text, rect });
        return error.CutOff;
    }
};

test "only a signature that this device can check makes a device verified" {
    var known: InspectedDevices = try .init(alice, &.{
        found("UNSIGNED", "Laptop", .unsigned),
        found("LOCAL", null, .local_only),
        found("BLOCKED", null, .blocked),
        found("SIGNED", "Phone", .signed),
        found("OWNER", null, .owner_signed),
        found("KEYLESS", "", .keyless),
        gone: {
            var device = found("GONE", null, .signed);
            device.is_deleted = true;
            break :gone device;
        },
    });
    defer known.deinit();
    const Expected = struct { Text, Text, InspectedDevices.DeviceEntry.Trust };
    const table = [_]Expected{
        .{ "BLOCKED", "Blocked", .blocked },
        .{ "KEYLESS", "Unknown", .unknown },
        // Trusted here only, like the own device before encryption was set up.
        .{ "LOCAL", "Not verified", .not_verified },
        .{ "OWNER", "Not verified", .not_verified },
        .{ "SIGNED", "Verified", .verified },
        .{ "UNSIGNED", "Not verified", .not_verified },
    };
    try expectEqual(table.len, known.devices.len);
    for (table, known.devices) |row, device| {
        try expectEqualStrings(row[0], device.device_id);
        try expectEqual(row[2], device.trust());
        try expectEqualStrings(row[1], device.trust().label());
        try expectEqual(row[2] == .verified, device.isTrusted());
    }
    try expectEqualStrings(key, known.devices[4].ed25519.?);
    try expect(known.devices[3].cross_signed_by_owner and !known.devices[5].cross_signed_by_owner);
    // Without a name, the ID stands for it.
    try expectEqualStrings("KEYLESS", known.devices[1].name());

    // Blocked wins over a valid signature.
    known.devices[4].blocked = true;
    try expectEqual(.blocked, known.devices[4].trust());
}

test "the devices page recommends, filters and opens one device at a time, in every preset and width" {
    var s: Stage = .{};
    try s.start();
    defer s.deinit();
    try s.has("Reading your devices…");
    try s.has("Unknown");
    try s.know(&.{
        found("HERE", "Zatrix", .signed),
        found("PHONE", "Phone", .signed),
        found("LAPTOP", "Laptop", .unsigned),
        found("TABLET", "Tablet", .blocked),
    });
    for (0..design.presets.len) |preset| for (sizes) |size| {
        s.preset = preset;
        s.devices = .{};
        s.tester.resize(size[0], size[1]);
        s.frame();
        // What is blocked was dealt with.
        try s.fits("1 other device is not verified. Verify it if it is yours.");
        try s.has("Other devices (3)");
        for ([_]Text{ "Refresh", "Review", "All", "Unverified", "Sign out…" }) |label| try s.fits(label);
        try expect(!s.tester.hasText("Verify this device") and !s.tester.hasText("LAPTOP"));

        try s.click("Review");
        try expectEqual(.unverified, s.devices.filter);
        try expect(s.tester.hasText("Laptop") and s.tester.hasText("Tablet") and !s.tester.hasText("Phone"));
        try s.click("Laptop");
        for ([_]Text{ "LAPTOP", grouped, "Verify", "Block on this device" }) |text| try s.fits(text);
        try s.has("Nothing proves that it is yours. Verify it if you know it, or block it.");
        try s.has("Blocking counts only here: this device sends it no new message keys, your other devices still do, and it stays signed in.");
        try s.click("Verify");
        try expectEqualStrings("LAPTOP", s.asked.verify);
        try s.click("Block on this device");
        try expect(s.asked.set_blocked.blocked);

        // The other one closes.
        try s.click("Tablet");
        try expect(s.tester.hasText("TABLET") and !s.tester.hasText("LAPTOP") and !s.tester.hasText("Verify"));
        try s.click("Unblock");
        try expect(!s.asked.set_blocked.blocked);
        try expectEqualStrings("TABLET", s.asked.set_blocked.device_id);
        try s.click("Tablet");
        try expect(!s.tester.hasText("TABLET"));

        s.devices.filter = .verified;
        s.frame();
        try expect(s.tester.hasText("Phone") and !s.tester.hasText("Laptop") and !s.tester.hasText("Tablet"));
        try s.click("Phone");
        try s.has("Signed with your encryption identity, so it is yours.");
        try expect(!s.tester.hasText("Verify"));
        // The own device has details too.
        try s.click("Zatrix");
        try expect(s.tester.hasText("HERE") and s.tester.hasText(grouped) and !s.tester.hasText("PHONE"));
        try s.click("Sign out…");
        try expectEqual(.sign_out, std.meta.activeTag(s.asked));
    };
}

test "a device that is not verified itself verifies no other one, and says how to change that" {
    var s: Stage = .{};
    try s.start();
    defer s.deinit();
    try s.know(&.{ found("HERE", "Zatrix", .unsigned), found("PHONE", "Phone", .owner_signed) });
    try s.has("Not verified");
    try s.click("Phone");
    try expect(!s.tester.hasText("Verify"));
    try s.has("Your account signed it, but this device cannot check that until it is verified itself.");
    try s.has("Verify this device first. Then it can verify the others.");
    try s.click("Verify this device");
    try expectEqual(.verify_this, std.meta.activeTag(s.asked));
    try s.click("Use recovery key…");
    try expectEqual(.open_encryption, std.meta.activeTag(s.asked));

    // Nobody could answer.
    s.asked = .none;
    try s.know(&.{found("HERE", "Zatrix", .unsigned)});
    try s.has("You are signed in nowhere else.");
    try s.click("Verify this device");
    try expectEqual(.none, std.meta.activeTag(s.asked));

    // There is no identity yet that could sign it.
    s.setup.has_identity = false;
    s.frame();
    try expect(!s.tester.hasText("Verify this device"));
    try s.click("Set up encryption…");
    try expectEqual(.open_encryption, std.meta.activeTag(s.asked));
}

test "the devices page says why devices are not known" {
    var s: Stage = .{};
    try s.start();
    defer s.deinit();
    try s.know(&.{ found("HERE", "Zatrix", .signed), found("PHONE", "Phone", .signed) });
    s.is_offline = true;
    s.frame();
    try s.has("Offline. This is what this device knew last, and nothing can be verified until the connection is back.");
    try s.has("Phone");
    for ([_]struct { Inbox.Crypto.Status, Text }{
        .{ .disabled, "This build has no encryption, so it cannot tell which of your devices are verified. Build with -Dcrypto=true to list them." },
        .{ .closed, "The encryption keys of this device are being opened." },
        .{ .locked, "Your devices cannot be checked while the system keyring is locked. Unlock it and try again." },
        .{ .failed, "Your devices cannot be checked, as the encryption keys of this device could not be opened. They are still on the disk, unchanged." },
    }) |case| {
        s.status = case[0];
        s.frame();
        // What was read before is not shown as if it still held.
        for ([_]Text{ case[1], "HERE", "Unknown", "Sign out…" }) |text| try s.has(text);
        try expect(!s.tester.hasText("Phone") and !s.tester.hasText("Verified"));
        try expectEqual(case[0] == .locked or case[0] == .failed, s.tester.hasText("Retry unlock"));
    }
    try s.click("Retry unlock");
    try expectEqual(.retry_crypto, std.meta.activeTag(s.asked));
}

const alone = [_]Inbox.Crypto.Device{ found("HERE", null, .signed), found("PHONE", null, .unsigned), found("OLD", null, .owner_signed) };

test "a sign-out says what would be lost, and happens only after the second click" {
    var s: Stage = .{ .page = .sign_out };
    try s.start();
    defer s.deinit();
    const Case = struct {
        risk: std.meta.Tag(SignOut.Risk),
        says: Text,
        /// The way out that keeps the keys.
        primary: ?struct { Text, SignOut.Choice } = null,
        confirm: Text = "Sign out",
    };
    const cases = [_]Case{
        .{ .risk = .no_encryption, .says = "This build has no encryption, so there are no message keys on this device to lose." },
        .{ .risk = .checking, .says = "Still checking your devices and your key backup…", .confirm = "Sign out anyway" },
        .{ .risk = .unchecked, .says = "Could not check your key backup" },
        .{ .risk = .other_device, .says = "You stay signed in on another verified device, which can verify this one when you come back." },
        .{ .risk = .backed_up, .says = "All room keys of this device are backed up. You need your recovery key to read encrypted history when you sign in again, so make sure that you have it." },
        .{ .risk = .not_backed_up, .says = "3 room keys are only on this device. Messages that need them may stay unreadable after you sign out.", .primary = .{ "Back up now", .back_up }, .confirm = "Sign out anyway" },
        .{ .risk = .no_backup, .says = "You may lose your encrypted history", .primary = .{ "Set up key backup", .set_up_backup }, .confirm = "Sign out anyway" },
    };
    for (cases) |case| {
        s.status = if (case.risk == .no_encryption) .disabled else .ready;
        s.is_offline = case.risk == .unchecked;
        s.setup.stale = case.risk == .checking;
        s.setup.is_backup_known = true;
        s.setup.backup = .{ .on = case.risk != .no_backup, .recoverable = true, .server = true, .replaced = false, .total = 10, .backed_up = if (case.risk == .not_backed_up) 7 else 10 };
        try s.know(if (case.risk == .other_device) &.{ found("HERE", null, .signed), found("PHONE", null, .signed) } else &alone);
        for (0..design.presets.len) |preset| for (sizes) |size| {
            s.preset = preset;
            s.tester.resize(size[0], size[1]);
            for ([_]SignOut.Scope{ .account, .device }) |scope| {
                s.sign_out.scope = scope;
                s.choice = .none;
                s.frame();
                try s.fits(case.says);
                try expectEqual(scope == .device, s.tester.hasText("The server could not be told, so this device stays in the list of your account."));
                for ([_]Text{ case.confirm, if (case.primary) |primary| primary[0] else "Cancel" }) |label| try s.fits(label);
                // Escape and Cancel keep the session.
                _ = s.tester.shortcut(.{ .key = ui.Shortcut.escape });
                s.frame();
                try expect(s.sign_out.scope == null and s.choice == .none);
                s.sign_out.scope = scope;
                s.frame();
                if (case.primary) |primary| {
                    try s.click(primary[0]);
                    try expectEqual(primary[1], s.choice);
                } else {
                    try s.click("Cancel");
                    try expectEqual(.none, s.choice);
                }
                try expect(s.sign_out.scope == null);
                s.sign_out.scope = scope;
                s.frame();
                try s.click(case.confirm);
                try expect(s.choice == .sign_out and s.sign_out.scope == null);
            }
        };
    }
}

test "a backup counts for a sign-out only while it is known and can be recovered" {
    var setup: EncryptionSetup = .{ .stale = false };
    defer setup.deinit();
    var known: InspectedDevices = try .init(alice, &alone);
    defer known.deinit();
    var env: SignOut.Env = .{ .status = .ready, .is_offline = false, .setup = &setup, .devices = known.devices, .device_id = "HERE" };
    // The server did not answer, and an older answer stands for nothing.
    try expectEqual(.unchecked, std.meta.activeTag(SignOut.risk(env)));
    setup.backup = .{ .on = true, .recoverable = true, .server = true, .replaced = false, .total = 1, .backed_up = 1 };
    try expectEqual(.unchecked, std.meta.activeTag(SignOut.risk(env)));
    setup.is_backup_known = true;
    try expectEqual(.backed_up, std.meta.activeTag(SignOut.risk(env)));
    setup.backup.?.recoverable = false;
    try expectEqual(.no_backup, std.meta.activeTag(SignOut.risk(env)));
    env.devices = null;
    try expectEqual(.checking, std.meta.activeTag(SignOut.risk(env)));
    for ([_]Inbox.Crypto.Status{ .locked, .failed }) |status| {
        env.status = status;
        try expectEqual(.unchecked, std.meta.activeTag(SignOut.risk(env)));
    }
}

test "a session ends only once the dialog is confirmed" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    for ([_]Text{ "Sign out", "Sign out…" }) |label| {
        ws.settings.is_open = true;
        ws.settings.tab = .devices;
        app.frame();
        try app.click(label);
        try app.waitText("Sign out?");
        try expect(app.state.session != null and app.state.pending == null);
        app.escape();
        try expect(ws.sign_out.scope == null and ws.settings.is_open and app.state.session != null);
    }
    try expectEqual(0, app.hub.count("/logout"));
    try desktop.clickSignOut(&app.tester);
    try desktop.settleRequest(&app.state, &app.tester);
    try expect(app.state.session == null);
    try expectEqual(1, app.hub.count("/logout"));
}

fn flowIn(phase: Flow.Phase) Flow {
    return .{
        .flow_id = "flow",
        .other_user_id = alice,
        .other_device_id = "PHONE",
        .room_id = null,
        .phase = phase,
        .we_started = false,
        .is_self_verification = true,
        .emojis = null,
        .decimals = null,
        .cancel_info = null,
    };
}

test "a verification asks from any screen, names the device and speaks in words" {
    var s: Stage = .{ .page = .verification };
    try s.start();
    defer s.deinit();
    try s.know(&.{ found("HERE", "Zatrix", .signed), found("PHONE", "Alice's phone", .unsigned) });
    const Case = struct { Flow.Phase, Text, ?Text, Text };
    const cases = [_]Case{
        .{ .requested, "Waiting for an answer", null, "Cancel" },
        .{ .received, "New request", "Accept", "Decline" },
        .{ .ready, "Ready to compare", "Compare emojis", "Cancel" },
        .{ .started, "Preparing the emojis", null, "Cancel" },
        .{ .start_received, "Ready to compare", "Compare emojis", "Cancel" },
        .{ .accepted, "Preparing the emojis", null, "Cancel" },
        .{ .keys_exchanged, "Compare the emojis", "They match", "They don't match" },
        .{ .confirmed, "Waiting for the other side", null, "Cancel" },
    };
    for (0..design.presets.len) |preset| for (sizes) |size| {
        s.preset = preset;
        s.tester.resize(size[0], size[1]);
        for (cases) |case| {
            var flow = flowIn(case[0]);
            if (case[0] == .keys_exchanged) {
                flow.emojis = @splat(.{ .index = 0, .symbol = "🐶", .description = "Dog" });
                flow.decimals = .{ 1234, 5678, 9012 };
            }
            s.worker.verifications.items = &.{flow};
            defer s.worker.verifications.items = &.{};
            s.frame();
            const is_new = case[0] == .received;
            try s.fits(if (is_new) "Verification request from Alice's phone (PHONE)" else "The verification with Alice's phone (PHONE) is not finished.");
            try s.click(if (is_new) "Review" else "Continue");
            try expect(s.verification.is_open);
            try s.fits("With Alice's phone (PHONE)");
            try s.fits(case[1]);
            try s.fits(case[3]);
            if (case[2]) |next| try s.fits(next);
            // Neither what the machine calls it nor the user themselves.
            try expect(!s.tester.containsText("_") and !s.tester.containsText(alice));
            if (case[0] == .keys_exchanged) {
                try s.fits("Dog");
                try s.fits("Or the numbers: 1234 5678 9012");
            }
            _ = s.tester.shortcut(.{ .key = ui.Shortcut.escape });
            s.frame();
            try expect(!s.verification.is_open);
        }
    };

    // Each button sends its step once.
    for ([_]struct { Flow.Phase, Text, Inbox.Crypto.VerificationAction }{
        .{ .received, "Accept", .accept_request },
        .{ .received, "Decline", .cancel },
        .{ .ready, "Compare emojis", .start_sas },
        .{ .start_received, "Compare emojis", .accept_sas },
        .{ .keys_exchanged, "They match", .confirm },
        .{ .keys_exchanged, "They don't match", .mismatch },
    }) |case| {
        s.worker.verifications.items = &.{flowIn(case[0])};
        defer s.worker.verifications.items = &.{};
        s.verification.show("flow");
        s.frame();
        const before = s.worker.actions.items.len;
        try s.click(case[1]);
        try s.click(case[1]);
        try expectEqual(before + 1, s.worker.actions.items.len);
        try expectEqual(case[2], s.worker.actions.items[before].request.verification_action.action);
        s.verification.deinit();
    }

    // A finished one asks for nothing anymore, and the dialog says how it went.
    for ([_]struct { Flow.Phase, Text, Text }{
        .{ .done, "Verified", "Both devices trust each other now." },
        .{ .cancelled, "Not verified", "It took too long. Try again." },
    }) |case| {
        var flow = flowIn(case[0]);
        if (case[0] == .cancelled) flow.cancel_info = .{ .code = "m.timeout", .reason = "words of the other side", .cancelled_by_us = false };
        s.worker.verifications.items = &.{flow};
        defer s.worker.verifications.items = &.{};
        s.frame();
        try expect(!s.tester.hasText("Continue"));
        s.verification.show("flow");
        s.frame();
        try s.has(case[1]);
        try s.has(case[2]);
        try expect(!s.tester.containsText("words of the other side"));
        try s.click("Done");
        try expect(!s.verification.is_open);
    }

    // Somebody else is named by their ID.
    var other = flowIn(.received);
    other.is_self_verification = false;
    other.other_user_id = "@bob:matrix.test";
    s.worker.verifications.items = &.{other};
    defer s.worker.verifications.items = &.{};
    s.frame();
    try s.has("Verification request from @bob:matrix.test");
}

test "account, encryption and devices are pages of their own, and the preview ends without a question" {
    var state: desktop.State = .{ .io = io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1040, .height = 900 });
    defer tester.deinit();
    tester.settle(0.2);
    state.workspace.settings.is_open = true;
    for (0..design.presets.len) |preset| for ([_]f32{ 1040, 700, 375 }) |width| {
        state.gallery.preset = preset;
        tester.resize(width, 900);
        for ([_]struct { Text, Text }{
            .{ "Account", "Connection details" },
            .{ "Encryption", "Sign in to verify devices and recover encrypted messages." },
            .{ "Devices", "Sign in to see your devices and verify them." },
        }) |page| {
            tester.ctx.changed = true;
            tester.settle(0.2);
            try tester.clickText(page[0]);
            tester.settle(0.2);
            for ([_]Text{ "Connection details", "Sign in to verify devices and recover encrypted messages.", "Sign in to see your devices and verify them." }) |text| {
                try expectEqual(std.mem.eql(u8, text, page[1]), tester.hasText(text));
            }
        }
    };
    state.workspace.settings.tab = .account;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try tester.clickText("Exit preview");
    tester.settle(0.2);
    try expect(!state.preview and tester.hasText("Sign in to Matrix"));
}
