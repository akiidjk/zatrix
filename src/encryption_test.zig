//! Headless user flows of encryption setup against the loopback homeserver. They need `-Dcrypto`.
const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
pub const room = "!secret:matrix.test";

const login_password = "synthetic";
const account_password = "uia-only-password";
const passphrase = "synthetic passphrase";

const set_up_banner = "Encryption is not set up for your account.";
const not_held = "This device does not hold your encryption identity.";
pub const ready = "Cross-signing and key backup are ready.";
const backup_exists = "A key backup exists on the server, but this device does not use it. Connect to it with its recovery key, or replace it.";

/// Devices `A` and `C` of alice and `B` of bob.
pub fn startHub(hub: *TestHomeserver) !void {
    try hub.start(&.{.{ .id = room, .encrypted = true, .members = &.{ alice, bob } }});
    try hub.register(alice, "A");
    try hub.register(bob, "B");
    try hub.register(alice, "C");
    hub.password = account_password;
}

pub const Device = struct {
    hub: *TestHomeserver,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    state: desktop.State,
    tester: ui.Tester,

    /// Opens the app at its sign-in form.
    pub fn launch(self: *Device, hub: *TestHomeserver) !void {
        self.hub = hub;
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.state = .{ .io = io, .data_root = self.root };
        try self.tester.init(std.testing.allocator, self.state.uiView(), .{ .width = 1200, .height = 1600 });
        errdefer self.deinit();
        try desktop.settleRequest(&self.state, &self.tester);
        var url: [64]u8 = undefined;
        self.state.server.set(try hub.server.baseUrl(&url));
    }

    /// Signs in as the registered device at `index`.
    pub fn start(self: *Device, hub: *TestHomeserver, index: usize) !void {
        try self.launch(hub);
        errdefer self.deinit();
        self.state.user.set("alice");
        self.state.password.set(login_password);
        hub.login_device = index;
        try self.tester.clickText("Sign in");
        try desktop.settleRequest(&self.state, &self.tester);
        try std.testing.expect(self.state.session != null);
        self.state.workspace.setup.banner_dismissed = false;
    }

    pub fn deinit(self: *Device) void {
        self.tester.deinit();
        self.state.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    pub fn setup(self: *Device) *@import("ui/EncryptionSetup.zig") {
        return &self.state.workspace.setup;
    }

    pub fn frame(self: *Device) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.05);
    }

    pub fn waitText(self: *Device, text: Text) !void {
        // A key file takes many hashing rounds, which are slow in a debug build.
        const end = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(120));
        while (std.Io.Timestamp.now(io, .awake).nanoseconds < end.nanoseconds) {
            self.tester.settle(0.02);
            if (self.tester.hasText(text)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("missing text: {s}\n", .{text});
        for (self.tester.ctx.nodes.items) |node| if (node.content == .text) std.debug.print("  | {s}\n", .{node.content.text.str});
        return error.TextTimeout;
    }

    /// Waits until no request of the panel runs, so that its buttons react.
    pub fn idle(self: *Device) !void {
        for (0..20000) |_| {
            self.tester.settle(0.02);
            const s = self.setup();
            const d = &self.state.workspace.own_devices;
            if (s.running == null and s.identity_id == null and s.keys_id == null and s.backup_id == null and
                d.listed_id == null and d.account_id == null and !self.state.workspace.worker.hasPendingActions())
            {
                self.frame();
                return;
            }
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.Busy;
    }

    /// Waits for the answers of all requests. `idle` leaves out those that the running job took.
    pub fn settled(self: *Device) !void {
        const worker = &self.state.workspace.worker;
        for (0..20000) |_| {
            self.tester.settle(0.02);
            if (!worker.hasPendingActions() and worker.active_job != .work) return self.frame();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.Busy;
    }

    pub fn click(self: *Device, label: Text) !void {
        try self.waitText(label);
        try self.idle();
        // Wait for any in-flight job layout shift (e.g. encryption banner appearing) to stabilize.
        var at = self.tester.findText(label);
        var still: usize = 0;
        for (0..200) |_| {
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
            self.tester.settle(0.05);
            const now = self.tester.findText(label);
            if (now != null and std.meta.eql(now, at)) {
                still += 1;
                if (still >= 5) break;
            } else {
                still = 0;
                at = now;
            }
        }
        // The Settings dialog is at most 820 tall, so scroll its content into view when open.
        if (self.state.workspace.settings.is_open and !self.state.workspace.verification.is_open and self.state.workspace.sign_out.scope == null) {
            const middle = self.tester.ctx.size.h / 2;
            for (0..8) |_| {
                const rect = self.tester.findText(label) orelse break;
                if (@abs(rect.y - middle) <= 300) break;
                self.tester.scroll(self.tester.ctx.size.w / 2, middle, middle - rect.y);
                self.tester.settle(0.05);
            }
        }
        try self.tester.clickText(label);
        self.frame();
    }

    pub fn openSecurity(self: *Device) void {
        self.state.workspace.settings.is_open = true;
        self.state.workspace.settings.tab = .encryption;
        self.frame();
    }

    pub fn openDevices(self: *Device) void {
        self.state.workspace.settings.is_open = true;
        self.state.workspace.settings.tab = .devices;
        self.frame();
    }

    /// Creates the identity and the backup. The result is the recovery key, owned by the caller.
    pub fn setUpAll(self: *Device) ![]u8 {
        self.openSecurity();
        try self.click("Set up encryption");
        try self.click("Turn on key backup");
        const key = try self.newKey();
        errdefer gpa.free(key);
        try self.click("I saved my recovery key");
        try self.waitText(ready);
        return key;
    }

    pub fn newKey(self: *Device) ![]u8 {
        try self.waitText("Your new recovery key");
        const key = self.setup().new_key.?;
        try std.testing.expect(self.tester.hasText(key));
        return gpa.dupe(u8, key);
    }
};

fn expectNotOnDisk(dir: std.Io.Dir, secret: Text) !void {
    try std.testing.expect(!try @import("client/tests.zig").dirContains(dir, secret));
}

/// The server may see the account password in the request that asks for it, and nowhere else.
fn expectPasswordOnlyInUia(hub: *TestHomeserver) !void {
    hub.mutex.lockUncancelable(io);
    defer hub.mutex.unlock(io);
    for (hub.log.items, hub.bodies.items) |line, body| {
        try std.testing.expect(std.mem.find(u8, line, account_password) == null);
        if (std.mem.find(u8, body, account_password) == null) continue;
        try std.testing.expect(std.mem.find(u8, line, "keys/device_signing/upload") != null);
    }
}

pub fn skipWithoutCrypto() !void {
    if (!Inbox.Crypto.enabled) return error.SkipZigTest;
}

test "a first device sets up encryption, and the recovery key is shown once and held" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();

    try a.waitText(set_up_banner);
    try a.click("Review encryption");
    try a.click("Set up encryption");
    try a.click("Turn on key backup");
    const key = try a.newKey();
    defer gpa.free(key);

    // Nothing in the app leaves the panel.
    _ = a.tester.shortcut(.{ .key = ui.Shortcut.escape });
    _ = a.tester.shortcut(.{ .key = ',', .cmd = true });
    _ = a.tester.shortcut(.{ .key = 'k', .cmd = true });
    a.frame();
    try a.tester.clickText("Close");
    a.frame();
    try a.tester.clickText("Appearance");
    a.frame();
    try a.tester.clickText("Sign out");
    a.frame();
    try std.testing.expect(a.state.session != null);
    try std.testing.expect(a.state.workspace.settings.is_open);
    try std.testing.expectEqual(.encryption, a.state.workspace.settings.tab);
    try std.testing.expect(!a.state.workspace.quick_switcher_open);
    try std.testing.expect(a.tester.hasText(key));

    try a.click("Copy");
    try std.testing.expectEqualStrings(key, a.tester.clipboard.items);

    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    const dir = try files.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "key.txt" });
    defer gpa.free(path);
    a.setup().dialog_path = path;
    try a.click("Save to file…");
    try a.waitText("Recovery key saved. Move the file somewhere safe.");
    const saved = try files.dir.readFileAlloc(io, "key.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings(key, std.mem.trimEnd(u8, saved, "\n"));
    if (std.Io.File.Permissions.has_executable_bit) {
        const stat = try files.dir.statFile(io, "key.txt", .{});
        try std.testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
    try files.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "keep me" });
    const other = try std.fs.path.join(gpa, &.{ dir, "other.txt" });
    defer gpa.free(other);
    a.setup().dialog_path = other;
    try a.click("Save to file…");
    try a.waitText("That file already exists. Choose another name.");
    const kept = try files.dir.readFileAlloc(io, "other.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("keep me", kept);

    try a.click("I saved my recovery key");
    try a.waitText(ready);
    try std.testing.expectEqual(null, a.setup().new_key);
    try std.testing.expect(!a.tester.hasText(key));
    try a.click("Close");
    try std.testing.expect(!a.tester.hasText("Review encryption"));

    a.openSecurity();
    try a.click("Back up now");
    try a.waitText("0/0 room keys backed up");

    try a.click("Turn off backup…");
    try a.waitText("This device stops adding keys to the backup. The backup and the keys already in it stay on the server, and the recovery key keeps working.");
    try a.click("Turn off backup");
    try a.waitText(backup_exists);
    try std.testing.expectEqual(1, hub.backups.items.len);

    try a.click("Replace backup…");
    try a.click("Cancel");
    try std.testing.expectEqual(1, hub.backups.items.len);
    try a.click("Replace backup…");
    try a.waitText("Replacing creates a new backup and a new recovery key. The old recovery key stops working, and keys that are only in the old backup are lost.");
    try a.click("Replace and create a new key");
    const replaced = try a.newKey();
    defer gpa.free(replaced);
    try std.testing.expect(!std.mem.eql(u8, key, replaced));
    try std.testing.expectEqual(2, hub.backups.items.len);
    try a.click("I saved my recovery key");
    try a.waitText(ready);

    for ([_]Text{ key, replaced }) |secret| {
        try hub.expectNeverReceived(secret);
        try expectNotOnDisk(a.tmp.dir, secret);
    }
}

test "a backup without a recovery key is not called ready, also after a restart" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();

    a.openSecurity();
    try a.click("Set up encryption");
    // The backup is created, and then its key cannot be stored.
    hub.fault = .{ .match = "/account_data/m.secret_storage.key.", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try a.click("Turn on key backup");
    try a.waitText("Key backup setup did not finish. No recovery key was created.");
    try std.testing.expectEqual(1, hub.backups.items.len);

    // A restart forgets the failure, but the server still tells.
    a.setup().deinit();
    a.setup().* = .{};
    try a.waitText("Key backup is on, but no recovery key can open it.");
    try a.idle();
    try std.testing.expect(!a.tester.hasText(ready));
    try a.click("Create recovery key");
    const key = try a.newKey();
    defer gpa.free(key);
    try a.click("I saved my recovery key");
    try a.waitText(ready);
    try std.testing.expectEqual(1, hub.backups.items.len);
}

test "a replacement that broke off is reported until the same key finishes it" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    gpa.free(try a.setUpAll());
    try a.click("Turn off backup…");
    try a.click("Turn off backup");
    try a.click("Replace backup…");
    // The old key and the old secret stay on the server, and look like a backup that can be recovered.
    hub.fault = .{ .match = "/account_data/m.secret_storage.key.", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try a.click("Replace and create a new key");
    try a.waitText("Key backup setup did not finish. No recovery key was created.");
    try a.click("Refresh status");
    try a.waitText("Key backup is on, but no recovery key can open it.");
    try a.idle();
    try std.testing.expect(!a.tester.hasText(ready));
    try std.testing.expect(!a.tester.hasText("Retry"));
    try a.click("Create recovery key");
    gpa.free(try a.newKey());
    try std.testing.expectEqual(2, hub.backups.items.len);
    try a.click("I saved my recovery key");
    try a.waitText(ready);
}

test "a replacement that broke off never replaces the recovery key that another client made meanwhile" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    gpa.free(try a.setUpAll());
    // Another client deleted the backup and left secret storage behind.
    hub.backups.clearRetainingCapacity();
    try a.click("Refresh status");
    try a.click("Turn on key backup");
    try a.click("Replace backup…");
    const default_key = "PUT /_matrix/client/v3/user/%40alice%3Amatrix.test/account_data/m.secret_storage.default_key";
    hub.fault = .{ .match = default_key, .status = "502 Bad Gateway", .after = true };
    try a.click("Replace and create a new key");
    try a.waitText("Key backup setup did not finish. No recovery key was created.");
    try a.click("Refresh status");
    // The old secret storage is gone, so nothing asks for its key.
    try a.waitText("Create recovery key");
    try std.testing.expect(!a.tester.hasText("Replace backup…"));
    const puts = hub.count(default_key);
    {
        hub.mutex.lockUncancelable(hub.server.io);
        defer hub.mutex.unlock(hub.server.io);
        const stored = hub.account_data.getPtr("user/%40alice%3Amatrix.test/account_data/m.secret_storage.default_key") orelse return error.NoDefaultKey;
        try stored.object.put(hub.arena.allocator(), "key", .{ .string = "newer" });
    }
    try a.click("Create recovery key");
    try a.waitText("This account already has secret storage. Enter its recovery key to use it, or replace it.");
    try std.testing.expectEqual(puts, hub.count(default_key));
}

test "a recovery key whose confirmation got lost is still shown, and no sign-out loses it" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    a.openSecurity();
    try a.click("Set up encryption");
    const default_key = "PUT /_matrix/client/v3/user/%40alice%3Amatrix.test/account_data/m.secret_storage.default_key";
    hub.fault = .{ .match = default_key, .status = "502 Bad Gateway", .after = true };
    try a.idle();
    hub.hold_method = "PUT";
    hub.hold_target = "/account_data/m.secret_storage.default_key";
    hub.hold_request.store(true, .release);
    defer hub.hold_request.store(false, .release);
    try a.click("Turn on key backup");
    try std.testing.expect(a.setup().running != null);
    try a.tester.clickText("Sign out");
    a.frame();
    try std.testing.expect(a.state.session != null and a.state.pending == null);
    hub.hold_request.store(false, .release);
    try a.waitText("Key backup setup did not finish. No recovery key was created.");
    try std.testing.expectEqual(1, hub.count(default_key));
    try a.click("Refresh status");
    try a.waitText("Key backup is on, but no recovery key can open it.");
    try a.click("Create recovery key");
    const key = try a.newKey();
    defer gpa.free(key);
    a.state.logout_offline_failed = true;
    a.frame();
    try std.testing.expect(!a.tester.hasText("Sign out on this device"));
    try std.testing.expectEqual(1, hub.backups.items.len);
    try a.click("I saved my recovery key");
    try a.waitText(ready);
    // It is the key that the server has.
    var c: Device = undefined;
    try c.start(&hub, 2);
    defer c.deinit();
    c.openSecurity();
    try c.waitText(not_held);
    c.setup().recovery_key.set(key);
    try c.click("Use recovery key");
    try c.waitText(ready);
}

test "a verified device notices the identity that arrives after the verification" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    gpa.free(try a.setUpAll());
    var c: Device = undefined;
    try c.start(&hub, 2);
    defer c.deinit();
    c.openSecurity();
    try c.waitText(not_held);
    // A device that does not know the keys of the new one yet ignores its request.
    try a.waitText("2 devices · 1 unverified");
    try c.click("Verify this device");
    try meet(&a, &c, .received);
    try step(&a, .accept_request);
    try meet(&c, &a, .ready);
    try step(&c, .start_sas);
    try meet(&a, &c, .start_received);
    try step(&a, .accept_sas);
    try meet(&a, &c, .keys_exchanged);
    try meet(&c, &a, .keys_exchanged);
    try step(&a, .confirm);
    try step(&c, .confirm);
    try meet(&c, &a, .done);
    for (0..1500) |_| {
        a.tester.settle(0.02);
        c.tester.settle(0.02);
        if (!c.tester.hasText(not_held)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.StillNotHeld;
}

/// Runs both devices until the verification of `one` is in `phase`.
fn meet(one: *Device, other: *Device, phase: @FieldType(Inbox.Crypto.Verification, "phase")) !void {
    for (0..3000) |_| {
        one.tester.settle(0.02);
        other.tester.settle(0.02);
        for (one.state.workspace.worker.verifications.items) |flow| if (flow.phase == phase) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("no verification is {t}\n", .{phase});
    return error.Timeout;
}

fn step(device: *Device, action: Inbox.Crypto.VerificationAction) !void {
    const worker = &device.state.workspace.worker;
    const flows = worker.verifications.items;
    _ = worker.submit(.{ .verification_action = .{ .user_id = alice, .flow_id = flows[flows.len - 1].flow_id, .action = action } }) orelse return error.Refused;
}

test "a failed identity reset is not repeated without a new confirmation" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    gpa.free(try a.setUpAll());
    var c: Device = undefined;
    try c.start(&hub, 2);
    defer c.deinit();

    c.openSecurity();
    try c.click("Reset identity…");
    hub.fault = .{ .match = "keys/device_signing/upload", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try c.click("Reset identity");
    try c.waitText("Encryption setup did not finish.");
    try c.idle();
    try std.testing.expect(!c.tester.hasText("Retry"));
    try std.testing.expect(c.tester.hasText("Reset identity…"));
}

test "a second device never creates an identity by itself, and takes it over with the recovery key" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var first: Device = undefined;
    try first.start(&hub, 0);
    defer first.deinit();
    const key = try first.setUpAll();
    defer gpa.free(key);

    var second: Device = undefined;
    try second.start(&hub, 2);
    defer second.deinit();
    try second.waitText("This device is not verified.");
    second.openSecurity();
    try second.waitText(not_held);
    try second.waitText("Verify this device");
    try std.testing.expect(!second.tester.hasText("Set up encryption"));
    try std.testing.expect(!second.tester.hasText("Turn on key backup"));
    const uploads = hub.count("keys/device_signing/upload");

    second.setup().recovery_key.set("EsTa wrong");
    try second.click("Use recovery key");
    try second.waitText("That recovery key does not match.");
    try std.testing.expectEqualStrings("", second.setup().recovery_key.text());

    second.setup().recovery_key.set(key);
    try second.click("Use recovery key");
    try second.waitText(ready);
    try std.testing.expectEqualStrings("", second.setup().recovery_key.text());
    try std.testing.expectEqual(uploads, hub.count("keys/device_signing/upload"));
    try hub.expectNeverReceived(key);
    try expectNotOnDisk(second.tmp.dir, key);
}

test "replacing an identity is confirmed and asks for the account password again after a wrong one" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var first: Device = undefined;
    try first.start(&hub, 0);
    defer first.deinit();
    const key = try first.setUpAll();
    defer gpa.free(key);

    var second: Device = undefined;
    try second.start(&hub, 2);
    defer second.deinit();
    second.openSecurity();
    try second.waitText(not_held);
    const uploads = hub.count("keys/device_signing/upload");

    try second.click("Reset identity…");
    try second.waitText("Reset identity");
    try second.click("Cancel");
    try std.testing.expectEqual(uploads, hub.count("keys/device_signing/upload"));

    // Leaving the tab wipes what was typed.
    try second.click("Reset identity…");
    try second.click("Reset identity");
    try second.waitText("Confirm password");
    second.setup().password.set("half typed");
    try second.click("Appearance");
    try std.testing.expectEqualStrings("", second.setup().password.text());
    second.openSecurity();

    try second.click("Reset identity…");
    try second.click("Reset identity");
    try second.waitText("Confirm password");
    second.setup().password.set("not the password");
    try second.click("Confirm password");
    try second.waitText("Wrong password. Enter it again.");
    try std.testing.expectEqualStrings("", second.setup().password.text());
    second.setup().password.set(account_password);
    try second.click("Confirm password");
    // The new identity is here, and the backup of the old one is offered for recovery or replacement.
    try second.waitText(backup_exists);
    try expectPasswordOnlyInUia(&hub);
    try expectNotOnDisk(second.tmp.dir, account_password);
}

test "a server that asks for another login stage is explained" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    a.openSecurity();
    try a.waitText("Set up encryption");
    hub.fault = .{ .match = "keys/device_signing/upload", .status = "401 Unauthorized", .body = "{\"flows\":[{\"stages\":[\"m.login.sso\"]}],\"params\":{},\"session\":\"s\"}" };
    try a.click("Set up encryption");
    try a.waitText("This server asks for a sign-in step that Zatrix does not support. Do this step in another Matrix client.");
    try std.testing.expect(!a.tester.hasText("Confirm password"));
}

test "existing secret storage takes its recovery key" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    const key = try a.setUpAll();
    defer gpa.free(key);
    // Another client deleted the backup and left secret storage behind.
    hub.backups.clearRetainingCapacity();
    try a.click("Refresh status");
    try a.click("Turn on key backup");
    try a.waitText("This account already has secret storage. Enter its recovery key to use it, or replace it.");
    a.setup().recovery_key.set(key);
    try a.click("Turn on with this key");
    try a.waitText(ready);
    try std.testing.expectEqual(null, a.setup().new_key);
    try std.testing.expectEqualStrings("", a.setup().recovery_key.text());
    try hub.expectNeverReceived(key);
}

test "the banner waits for the state of the account, and stays dismissed" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    hub.fault = .{ .match = "keys/query", .status = "500 Internal Server Error", .count = std.math.maxInt(usize) };
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    a.openSecurity();
    try a.waitText("Could not check the state of your account.");
    try std.testing.expect(a.tester.hasText("Checking…"));
    try std.testing.expect(!a.tester.hasText("Set up encryption"));
    try a.click("Close");
    try std.testing.expect(!a.tester.hasText("Review encryption"));

    hub.mutex.lockUncancelable(io);
    hub.fault = null;
    hub.mutex.unlock(io);
    a.openSecurity();
    try a.waitText("Set up encryption");
    try a.click("Close");
    try a.waitText(set_up_banner);
    try a.click("Dismiss");
    try std.testing.expect(!a.tester.hasText(set_up_banner));
    a.openSecurity();
    try a.waitText("Set up encryption");
    try a.click("Close");
    try std.testing.expect(!a.tester.hasText(set_up_banner));
}

test "room keys are exported to a file and imported on another device" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    a.openSecurity();
    try a.waitText("Set up encryption");
    _ = a.state.workspace.worker.enqueueText(room, "synthetic message") orelse return error.EnqueueRefused;
    for (0..2000) |_| {
        a.tester.settle(0.02);
        if (hub.count("/send/m.room.encrypted/") != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NothingSent;

    var files = std.testing.tmpDir(.{ .iterate = true });
    defer files.cleanup();
    const dir = try files.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "keys.txt" });
    defer gpa.free(path);
    a.setup().dialog_path = path;

    try a.click("Export room keys…");
    try a.waitText("The file can decrypt your encrypted messages. Keep it private and delete it when you no longer need it.");
    a.setup().passphrase.set("short");
    a.setup().passphrase_again.set("short");
    try a.click("Choose file and export");
    try a.waitText("Use at least 8 characters.");
    a.setup().passphrase.set(passphrase);
    a.setup().passphrase_again.set("something else");
    try a.click("Choose file and export");
    try a.waitText("The passphrases differ.");
    try std.testing.expectError(error.FileNotFound, files.dir.statFile(io, "keys.txt", .{}));
    a.setup().passphrase_again.set(passphrase);
    try a.click("Choose file and export");
    try a.waitText("Room keys exported.");
    try std.testing.expectEqualStrings("", a.setup().passphrase.text());
    try std.testing.expectEqualStrings("", a.setup().passphrase_again.text());
    try expectNotOnDisk(files.dir, passphrase);

    var second: Device = undefined;
    try second.start(&hub, 2);
    defer second.deinit();
    second.openSecurity();
    // Once the state is known, nothing above the form moves it anymore.
    try second.waitText("Set up encryption");
    second.setup().dialog_path = path;
    try second.click("Import room keys…");
    second.setup().import_passphrase.set("wrong passphrase");
    try second.click("Choose file and import");
    try second.waitText("Wrong passphrase, or not a room key file.");
    try std.testing.expectEqualStrings("", second.setup().import_passphrase.text());
    second.setup().import_passphrase.set(passphrase);
    try second.click("Choose file and import");
    try second.waitText("Imported 1 of 1 room keys, 0 failed.");
    try hub.expectNeverReceived(passphrase);
    try expectNotOnDisk(second.tmp.dir, passphrase);
}

test "a member's device is blocked and unblocked" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var b: Device = undefined;
    try b.start(&hub, 1);
    defer b.deinit();
    b.openSecurity();
    try b.waitText("Set up encryption");
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    a.state.workspace.side_panel_open = true;
    a.state.workspace.side_panel_tab = .members;
    a.frame();
    try a.click("Devices");
    try a.click("Block device");
    try a.waitText("Blocked");
    try a.waitText("A blocked device gets no new message keys from you. It can still read what it already received.");
    try a.click("Unblock");
    try a.waitText("Block device");
    try std.testing.expect(!a.tester.hasText("Blocked"));

    // A narrow window does not draw the open panel, so a failure shows in the room.
    const ws = &a.state.workspace;
    @memset(ws.inspected_devices.?.devices[0].device_id, 'X');
    ws.show_room = true;
    a.tester.resize(375, 700);
    a.frame();
    _ = ws.worker.submit(.{ .set_device_trust = .{ .user_id = ws.inspected_devices.?.user_id, .device_id = ws.inspected_devices.?.devices[0].device_id, .trust = .blacklisted } }) orelse return error.SubmitRefused;
    try a.settled();
    try std.testing.expect(a.tester.containsText("Action failed: "));
}

/// Runs both devices until the text shows on `one`.
pub fn waitBoth(one: *Device, other: *Device, text: Text) !void {
    for (0..3000) |_| {
        one.tester.settle(0.02);
        other.tester.settle(0.02);
        if (one.tester.hasText(text)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("missing text: {s}\n", .{text});
    return error.TextTimeout;
}

test "the settings list the own devices, and one of them is verified or blocked" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var c: Device = undefined;
    try c.start(&hub, 2);
    defer c.deinit();
    c.openSecurity();
    try c.waitText("Set up encryption");
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    a.openDevices();
    try a.waitText("Other devices (1)");
    // Nothing signed this device yet, so it is not verified either and cannot verify the other one.
    try a.waitText("2 devices · 2 unverified");
    try a.waitText("Set up encryption…");
    try a.click("C");
    try a.waitText("Verify this device first. Then it can verify the others.");
    try std.testing.expect(!a.tester.hasText("Verify"));
    try a.click("Block on this device");
    try a.waitText("Unblock");
    try a.click("Unblock");
    // The button comes back with the answer of the store.
    try a.waitText("Block on this device");

    gpa.free(try a.setUpAll());
    a.openDevices();
    try a.waitText("2 devices · 1 unverified");
    // A device that does not know the keys of the other one yet ignores its request.
    try c.waitText("2 devices · 2 unverified");
    // The request asks wherever the other device is.
    c.state.workspace.settings.is_open = false;
    c.state.workspace.main_view = .notifications;
    c.frame();
    try a.click("Verify");
    try a.waitText("Waiting for an answer");
    try a.waitText("With C");
    try waitBoth(&c, &a, "Verification request from A");
    try c.click("Review");
    try std.testing.expect(!c.tester.hasText("With alice (" ++ alice ++ ")"));
    try c.click("Accept");
    try waitBoth(&a, &c, "Ready to compare");
    // The dialog grows with the code, and the button moves.
    try waitBoth(&a, &c, "Copy as text");
    try a.click("Compare emojis");
    try waitBoth(&c, &a, "The other side waits for you to compare.");
    try c.click("Compare emojis");
    try waitBoth(&c, &a, "They match");
    try waitBoth(&a, &c, "They match");
    try std.testing.expect(a.tester.containsText("Or the numbers: "));
    const shown = a.state.workspace.worker.verifications.items;
    const other = c.state.workspace.worker.verifications.items;
    try std.testing.expectEqual(shown[shown.len - 1].decimals, other[other.len - 1].decimals);
    try c.click("They match");
    try a.click("They match");
    try waitBoth(&a, &c, "Both devices trust each other now.");
    try waitBoth(&c, &a, "Both devices trust each other now.");
    try a.click("Done");
    try waitBoth(&a, &c, "2 devices");
    try std.testing.expect(!a.tester.hasText("Not verified"));
    // The signature of the other device arrives there too.
    try c.click("Done");
    c.openDevices();
    try waitBoth(&c, &a, "2 devices");
}

test "a device shows its QR code, and the other one takes it as text" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var c: Device = undefined;
    try c.start(&hub, 2);
    defer c.deinit();
    c.openDevices();
    try c.waitText("You are signed in nowhere else.");
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    gpa.free(try a.setUpAll());
    a.openDevices();
    try a.waitText("2 devices · 1 unverified");
    try waitBoth(&c, &a, "2 devices · 2 unverified");
    c.state.workspace.settings.is_open = false;
    c.frame();
    try a.click("C");
    try a.click("Verify");
    try waitBoth(&c, &a, "Verification request from A");
    try c.click("Review");
    try c.click("Accept");
    try waitBoth(&a, &c, "Scan this code with C, or compare emojis.");
    try waitBoth(&a, &c, "Copy as text");
    try std.testing.expect(a.tester.hasText("Compare emojis"));
    try a.click("Copy as text");
    const verification = &c.state.workspace.verification;
    try waitBoth(&c, &a, "Enter a code…");
    try c.click("Enter a code…");
    verification.entry.text.set("synthetic");
    try c.click("Use code");
    try c.waitText("This is not the text of a QR code.");
    try std.testing.expectEqualStrings("", verification.entry.text.text());
    // As a file, with the text or with the bytes in it.
    const path = try std.fs.path.join(gpa, &.{ c.root, "code.txt" });
    defer gpa.free(path);
    try c.tmp.dir.writeFile(io, .{ .sub_path = "code.txt", .data = a.tester.clipboard.items });
    verification.entry.dialog_path = path;
    try c.click("Choose file…");
    try waitBoth(&c, &a, "Waiting for the other side");
    try waitBoth(&a, &c, "Your code was scanned");
    try a.click("Yes, it worked");
    try waitBoth(&a, &c, "Both devices trust each other now.");
    try waitBoth(&c, &a, "Both devices trust each other now.");
    try a.click("Done");
    try waitBoth(&a, &c, "2 devices");
}

test "signing out asks about the keys of the device, and leads to what keeps them" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    const ws = &a.state.workspace;
    a.openDevices();
    try a.waitText("Set up encryption…");
    try a.click("Sign out…");
    try a.waitText("You may lose your encrypted history");
    try a.click("Set up key backup");
    try std.testing.expect(a.state.session != null and ws.settings.is_open);
    try std.testing.expectEqual(.encryption, ws.settings.tab);
    gpa.free(try a.setUpAll());

    try a.click("Sign out");
    try a.waitText("All room keys of this device are backed up. You need your recovery key to read encrypted history when you sign in again, so make sure that you have it.");
    try a.click("Cancel");
    try std.testing.expect(a.state.session != null and ws.settings.is_open);
    try std.testing.expectEqual(0, hub.count("/logout"));
    try a.click("Sign out");
    try a.waitText("Cancel");
    try a.settled();
    try a.click("Sign out");
    try desktop.settleRequest(&a.state, &a.tester);
    try std.testing.expect(a.state.session == null);
    try std.testing.expectEqual(1, hub.count("/logout"));
}

test "a failure about devices is told once, in the room where it was asked for" {
    try skipWithoutCrypto();
    var hub: TestHomeserver = undefined;
    try startHub(&hub);
    defer hub.deinit();
    var b: Device = undefined;
    try b.start(&hub, 1);
    defer b.deinit();
    b.openSecurity();
    try b.waitText("Set up encryption");
    var a: Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    const ws = &a.state.workspace;
    ws.side_panel_open = true;
    ws.side_panel_tab = .members;
    a.frame();
    try a.click("Devices");
    try a.waitText("Block device");
    // The device is gone by the time it is blocked.
    @memset(ws.inspected_devices.?.devices[0].device_id, 'X');
    try a.click("Block device");
    try a.waitText("That did not work. Try again.");
    try std.testing.expectEqual(null, ws.action_notice);
    // Nothing is told in a panel that is closed.
    ws.side_panel_open = false;
    _ = ws.worker.submit(.{ .set_device_trust = .{ .user_id = ws.inspected_devices.?.user_id, .device_id = ws.inspected_devices.?.devices[0].device_id, .trust = .blacklisted } }) orelse return error.SubmitRefused;
    try a.waitText("Action failed: not possible right now");

    // Another page is open when the answer comes.
    ws.main_view = .notifications;
    a.frame();
    _ = ws.submitFrom(.ofRoom(room), .{ .set_device_trust = .{ .user_id = ws.inspected_devices.?.user_id, .device_id = ws.inspected_devices.?.devices[0].device_id, .trust = .blacklisted } }) orelse return error.SubmitRefused;
    try a.settled();
    try std.testing.expect(ws.action_notice != null);
    try std.testing.expect(!a.tester.containsText("Action failed: "));
    ws.main_view = .timeline;
    a.frame();
    try std.testing.expect(a.tester.containsText("Action failed: "));

    // The panel of a room does not stand in for the settings.
    ws.side_panel_open = true;
    a.frame();
    _ = ws.submitFrom(.settings, .{ .set_device_trust = .{ .user_id = ws.inspected_devices.?.user_id, .device_id = ws.inspected_devices.?.devices[0].device_id, .trust = .blacklisted } }) orelse return error.SubmitRefused;
    try a.settled();
    try std.testing.expectEqual(.settings, std.meta.activeTag(ws.action_notice.?.place));

    // An answer about somebody who is no longer asked about changes nothing.
    try std.testing.expectEqualStrings(bob, ws.inspected_devices.?.user_id);
    _ = ws.worker.submit(.{ .user_devices = .{ .user_id = alice } }) orelse return error.SubmitRefused;
    try a.settled();
    try std.testing.expectEqualStrings(bob, ws.inspected_devices.?.user_id);
}
