//! Which devices count as verified, and the three places that rest on it: the devices page of the
//! settings, the question before a sign-out and the verification dialog. The parts are drawn on their
//! own with made up states, in every preset and width. `encryption_test.zig` has the flows between
//! real devices.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const QrView = @import("ui/QrView.zig");
const EncryptionSetup = @import("ui/EncryptionSetup.zig");
const Devices = @import("ui/Devices.zig");
const OwnDevices = @import("ui/OwnDevices.zig");
const MessageText = @import("ui/MessageText.zig");
const RemoveDevices = @import("ui/RemoveDevices.zig");
const SignOut = @import("ui/SignOut.zig");
const Verification = @import("ui/Verification.zig");
const InspectedDevices = @import("Workspace.zig").InspectedDevices;
const App = @import("moderation_test.zig").App;
const lastBody = @import("moderation_test.zig").lastBody;
const session_gpa = std.heap.c_allocator;
const Flow = Inbox.Crypto.Verification;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const now_ms = 1_800_000_000_000;
const day_ms = std.time.ms_per_day;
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
    page: enum { devices, sign_out, verification, removal } = .devices,
    status: Inbox.Crypto.Status = .ready,
    is_offline: bool = false,
    known: ?InspectedDevices = null,
    management: OwnDevices.Management = .checking,
    failure: ?Inbox.Action.Failure.Kind = null,
    setup: EncryptionSetup = .{ .stale = false, .has_identity = true, .holds_identity = true },
    worker: Inbox.Worker = .{},
    devices: Devices = .{},
    sign_out: SignOut = .{},
    verification: Verification = .{},
    removal: RemoveDevices = .{},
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
        self.devices.deinit();
        self.removal.deinit();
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
                const asked = self.devices.view(c, sys, .{ .status = self.status, .is_preview = false, .is_offline = self.is_offline, .devices = devices, .device_id = "HERE", .setup = &self.setup, .now_ms = now_ms, .management = self.management, .failure = self.failure });
                if (asked != .none) self.asked = asked;
            },
            .sign_out => if (self.sign_out.scope != null) {
                const choice = self.sign_out.view(c, sys, .{ .status = self.status, .is_offline = self.is_offline, .setup = &self.setup, .devices = devices, .device_id = "HERE" });
                if (choice != .none) self.choice = choice;
            },
            .removal => if (self.removal.isOpen()) self.removal.view(c, sys, .{ .worker = &self.worker, .user_id = alice }),
            .verification => {
                const env: Verification.Env = .{ .worker = &self.worker, .devices = devices };
                self.verification.poll(&self.worker);
                self.verification.banner(c, sys, env);
                if (self.verification.is_open) self.verification.view(c, sys, io, env);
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
        s.devices.deinit();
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
        .{ .disabled, "This copy of Zatrix has no encryption, so it cannot tell which of your devices are verified." },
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

/// A device as the server lists it.
fn listed(id: Text, name: ?Text, ago_ms: ?i64) matrix.devices.Device {
    return .{
        .device_id = @constCast(id),
        .display_name = if (name) |text| @constCast(text) else null,
        .last_seen_ip = @constCast("192.0.2.1"),
        .last_seen_ts = if (ago_ms) |ago| now_ms - ago else null,
    };
}

test "the server decides which devices there are, and the crypto store only what is known about them" {
    const server = [_]matrix.devices.Device{
        listed("OLD", "Old laptop", 200 * day_ms),
        listed("NEVER", null, null),
        listed("PHONE", "Phone", 60_000),
        listed("BRIDGE", "Bridge", 60_000),
        listed("HERE", "Zatrix", 0),
    };
    const keys = [_]Inbox.Crypto.Device{ found("HERE", "stale name", .signed), found("PHONE", null, .unsigned), found("GONE", "Signed out", .signed) };
    var known: InspectedDevices = try .merge(alice, &server, &keys);
    defer known.deinit();
    const Row = struct { Text, Text, InspectedDevices.DeviceEntry.Trust };
    // The last used first, then by name, and those without a time at the end.
    const table = [_]Row{
        .{ "HERE", "Zatrix", .verified },
        .{ "BRIDGE", "Bridge", .no_encryption },
        .{ "PHONE", "Phone", .not_verified },
        .{ "OLD", "Old laptop", .no_encryption },
        .{ "NEVER", "NEVER", .no_encryption },
    };
    try expectEqual(table.len, known.devices.len);
    for (table, known.devices) |row, device| {
        try expectEqualStrings(row[0], device.device_id);
        try expectEqualStrings(row[1], device.name());
        try expectEqual(row[2], device.trust());
        try expectEqualStrings("192.0.2.1", device.last_seen_ip.?);
    }
    try expectEqualStrings("No encryption", known.devices[1].trust().label());
    try expectEqualStrings(key, known.devices[2].ed25519.?);

    // Nobody looked for keys, so a missing one says nothing.
    var unchecked: InspectedDevices = try .merge(alice, &server, null);
    defer unchecked.deinit();
    try expectEqual(server.len, unchecked.devices.len);
    for (unchecked.devices) |device| try expectEqual(.unknown, device.trust());
}

fn list(s: *Stage, server: []const matrix.devices.Device, keys: ?[]const Inbox.Crypto.Device) !void {
    if (s.known) |*known| known.deinit();
    s.known = try .merge(alice, server, keys);
    s.frame();
}

const two_old = [_]matrix.devices.Device{
    listed("HERE", "Zatrix", 0),
    listed("PHONE", "Phone", day_ms),
    // Not one millisecond more.
    listed("EDGE", "Edge", 90 * day_ms),
    listed("OLD", "Old laptop", 90 * day_ms + 1),
    listed("NEVER", "Bot", null),
};
const two_old_keys = [_]Inbox.Crypto.Device{ found("HERE", null, .signed), found("PHONE", null, .signed), found("EDGE", null, .signed), found("OLD", null, .unsigned) };

test "devices that were not used for 90 days are recommended for review, in every preset and width" {
    var s: Stage = .{ .management = .here };
    try s.start();
    defer s.deinit();
    try list(&s, &two_old, &two_old_keys);
    for (0..design.presets.len) |preset| for (sizes) |size| {
        s.preset = preset;
        s.devices.deinit();
        s.tester.resize(size[0], size[1]);
        s.frame();
        try s.fits("Security recommendations");
        try s.fits("1 other device is not verified. Verify it if it is yours.");
        try s.fits("1 other device was not used for more than 90 days. Remove it if you no longer need it.");
        try s.fits("Inactive for 90+ days · Details");
        for ([_]Text{ "Inactive", "No encryption", "Remove all other devices…" }) |label| try s.fits(label);

        // The second one is about the inactive device.
        const items = s.tester.ctx.a11y_items.items;
        var last: usize = 0;
        for (items, 0..) |item, index| if (std.mem.eql(u8, item.label, "Review")) {
            last = index;
        };
        const rect = s.tester.ctx.rects.get(items[last].id).?;
        s.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        s.frame();
        try expectEqual(.inactive, s.devices.filter);
        try expect(s.tester.hasText("Old laptop"));
        for ([_]Text{ "Phone", "Edge", "Bot" }) |name| try expect(!s.tester.hasText(name));
        try s.click("Old laptop");
        for ([_]Text{ "IP address", "192.0.2.1", "Last activity", "Remove…", "Rename" }) |text| try s.fits(text);
        try s.click("Remove…");
        try expectEqual(1, s.asked.remove.len);

        s.devices.filter = .all;
        s.devices.expanded_id = null;
        s.frame();
        try s.click("Bot");
        // Neither can be done without its keys.
        try s.has("It has no encryption keys, so it can read no encrypted messages and cannot be verified. Remove it if you do not know it.");
        try expect(!s.tester.hasText("Verify") and !s.tester.hasText("Block on this device") and !s.tester.hasText("Last activity"));
    };
}

test "the devices of the server show without encryption keys, and can be renamed and removed" {
    var s: Stage = .{ .management = .here };
    try s.start();
    defer s.deinit();
    try list(&s, &two_old, null);
    for ([_]Inbox.Crypto.Status{ .disabled, .closed, .locked, .failed }) |status| {
        s.status = status;
        s.devices.deinit();
        s.frame();
        for ([_]Text{ "Zatrix", "Phone", "Old laptop", "Unknown", "Other devices (4)" }) |text| try s.has(text);
        // Nothing says that they have no keys, or that this device is not verified.
        for ([_]Text{ "No encryption", "Not verified", "Use recovery key…" }) |text| try expect(!s.tester.hasText(text));
        try s.click("Phone");
        for ([_]Text{ "Rename", "Remove…" }) |label| try s.has(label);
        try expect(!s.tester.hasText("Block on this device"));
    }
    // The list stays when the server does not answer the next time.
    s.failure = .server;
    s.frame();
    try s.has("The server did not list your devices: server error.");
    try s.has("Phone");
    s.asked = .none;
    try s.click("Retry");
    try expectEqual(.refresh, std.meta.activeTag(s.asked));
}

fn boxOf(s: *Stage, name: Text) ?ui.Rect {
    for (s.tester.ctx.a11y_items.items) |item| {
        if (std.mem.startsWith(u8, item.label, "Select ") and std.mem.eql(u8, item.label["Select ".len..], name)) return s.tester.ctx.rects.get(item.id);
    }
    return null;
}

fn check(s: *Stage, name: Text) !void {
    const box = boxOf(s, name) orelse return error.NoBox;
    s.tester.click(box.x + box.w / 2, box.y + box.h / 2);
    s.frame();
}

test "chosen devices are removed together, and another filter forgets the choice" {
    var s: Stage = .{ .management = .here };
    try s.start();
    defer s.deinit();
    try list(&s, &two_old, &two_old_keys);
    for (0..design.presets.len) |preset| for (sizes) |size| {
        s.preset = preset;
        s.devices.deinit();
        s.tester.resize(size[0], size[1]);
        s.frame();
        // The boxes are always there, and there is nothing to remove yet.
        try expect(!s.tester.containsText("selected") and !s.tester.hasText("Remove…"));
        try check(&s, "Phone");
        for ([_]Text{ "Inactive", "Remove all other devices…" }) |label| try expect(!s.tester.hasText(label));
        try check(&s, "Edge");
        try check(&s, "Bot");
        try check(&s, "Edge");
        for ([_]Text{ "2 selected", "Cancel", "Remove…" }) |label| try s.fits(label);
        // A name opens the details as ever.
        try s.click("Zatrix");
        try s.has("2 selected");
        try s.click("Zatrix");
        try s.click("Remove…");
        try expectEqual(2, s.asked.remove.len);
        try expectEqualStrings("PHONE", s.asked.remove[0]);
        try expectEqualStrings("NEVER", s.asked.remove[1]);

        // Only the one about unverified devices is found by its text.
        try s.click("Review");
        try expectEqual(.unverified, s.devices.filter);
        try expect(s.devices.selected.count() == 0 and !s.tester.containsText("selected"));
        try check(&s, "Bot");
        try s.has("1 selected");
        try s.click("Cancel");
        try s.has("Inactive");
        // All of them, also those that the filter hides.
        try s.click("Remove all other devices…");
        try expectEqual(4, s.asked.remove.len);
        for (s.asked.remove) |id| try expect(!std.mem.eql(u8, id, "HERE"));
    };
    // Only a server without OAuth 2.0 lets a client do it.
    for ([_]OwnDevices.Management{ .checking, .failed, .browser, .elsewhere }) |management| {
        s.management = management;
        s.devices.deinit();
        s.frame();
        try s.click("Phone");
        for ([_]Text{ "Remove…", "Remove all other devices…" }) |label| try expect(!s.tester.hasText(label));
        try expectEqual(null, boxOf(&s, "Phone"));
        try expectEqual(management == .browser, s.tester.hasText("Manage in browser"));
        try expectEqual(management == .browser, s.tester.hasText("Remove in browser"));
    }
}

/// 101 characters of two bytes each.
const accents: [202]u8 = @bitCast(@as([101][2]u8, @splat("é".*)));

test "a new name has at most 100 characters, and says who sees it" {
    var s: Stage = .{ .management = .here };
    try s.start();
    defer s.deinit();
    try list(&s, &two_old, &two_old_keys);
    for (0..design.presets.len) |preset| for (sizes) |size| for ([_][2]Text{ .{ "Zatrix", "HERE" }, .{ "Phone", "PHONE" } }) |device| {
        s.preset = preset;
        s.devices.deinit();
        // High enough that no click misses a button further down.
        s.tester.resize(size[0], 1600);
        s.frame();
        try s.click(device[0]);
        try s.click("Rename");
        try expectEqualStrings(device[0], s.devices.new_name.text());
        for ([_]Text{ "People you talk to can see this name.", "Save", "Cancel" }) |text| try s.fits(text);
        s.asked = .none;
        s.devices.new_name.set(&accents);
        s.frame();
        try s.fits("101 characters are too many. At most 100 are allowed.");
        try s.click("Save");
        s.devices.new_name.set("  ");
        s.frame();
        try s.click("Save");
        try expectEqual(.none, std.meta.activeTag(s.asked));
        s.devices.new_name.set(" " ++ accents[0..200]);
        s.frame();
        try s.click("Save");
        try expectEqualStrings(device[1], s.asked.rename.device_id);
        try expectEqualStrings(accents[0..200], s.asked.rename.name);
        try s.click("Cancel");
        try expect(s.tester.hasText("Rename") and !s.tester.hasText("Save"));
    };
}

/// The settings of a signed-in account with devices on the server.
pub const Live = struct {
    app: App,

    pub fn start(self: *Live) !void {
        try self.app.start(alice, "{}");
        errdefer self.app.deinit();
        try self.add("PHONE", "Phone", 1);
        try self.add("OLD", "Old laptop", 100);
        try self.add("A", "Zatrix here", 0);
    }

    fn add(self: *Live, id: Text, name: Text, days_ago: i64) !void {
        const hub = &self.app.hub;
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        const a = hub.arena.allocator();
        if (!hub.users.contains(id)) try hub.users.put(a, id, alice);
        const seen = std.Io.Clock.real.now(io).toMilliseconds() - days_ago * day_ms;
        try hub.device_info.put(a, id, try std.fmt.allocPrint(a, "{{\"display_name\":\"{s}\",\"last_seen_ip\":\"192.0.2.1\",\"last_seen_ts\":{d}}}", .{ name, seen }));
    }

    fn show(self: *Live) !void {
        self.app.state.workspace.settings.is_open = true;
        self.app.state.workspace.settings.tab = .devices;
        self.app.frame();
        try self.app.waitText("Other devices (2)");
    }

    /// Scrolls to the text, and clicks once it stands still, as answers can still move it.
    pub fn click(self: *Live, label: Text) !void {
        const tester = &self.app.tester;
        const ws = &self.app.state.workspace;
        try self.app.waitText(label);
        var at = tester.findText(label);
        var still: usize = 0;
        for (0..2000) |_| {
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
            tester.settle(0.05);
            const now = tester.findText(label);
            still = if (now != null and std.meta.eql(now, at)) still + 1 else 0;
            at = now;
            if (still < 10) continue;
            still = 0;
            // The page scrolls between the title and the footer of the settings, which are at most 820 high.
            const rect = at.?;
            const middle = tester.ctx.size.h / 2;
            if (!ws.remove_devices.isOpen() and !ws.account_security.isOpen() and @abs(rect.y - middle) > 330) {
                tester.scroll(tester.ctx.size.w / 2, middle, middle - rect.y);
                continue;
            }
            return self.app.click(label);
        }
        return error.NeverStill;
    }

    pub fn wait(self: *Live, comptime done: fn (*Live) bool) !void {
        for (0..4000) |_| {
            self.app.tester.settle(0.05);
            if (done(self)) return self.app.frame();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }

    pub fn has(self: *Live, text: Text) bool {
        return self.app.tester.hasText(text);
    }
};

const list_path = "GET /_matrix/client/v3/devices";
const delete_path = "POST /_matrix/client/v3/delete_devices";

test "the server lists the devices once for each visit, not with every sync" {
    var live: Live = undefined;
    try live.start();
    defer live.app.deinit();
    const app = &live.app;
    try expectEqual(0, app.hub.count(list_path));
    try live.show();
    // The crypto store may have found this device since, which counts as one more reason.
    const before = app.hub.count(list_path);
    try expect(before >= 1 and before <= 2);
    try expectEqual(1, app.hub.count("/auth_metadata"));
    const syncs = app.state.workspace.worker.syncs;
    for (0..3) |index| {
        try app.hub.receiveMessage("!room:matrix.test", "@bob:matrix.test", "{\"msgtype\":\"m.text\",\"body\":\"again\"}");
        for (0..4000) |_| {
            app.tester.settle(0.05);
            if (app.state.workspace.worker.syncs > syncs + index) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.Timeout;
    }
    try expect(app.hub.count(list_path) <= 2);

    // A failure keeps what was there.
    app.hub.fault = .{ .match = list_path, .status = "500 Internal Server Error" };
    try live.click("Refresh");
    try app.waitText("The server did not list your devices: server error.");
    try expect(live.has("Phone") and live.has("Old laptop"));
    try live.add("TABLET", "Tablet", 0);
    try live.click("Retry");
    try app.waitText("Other devices (3)");
    try expect(!live.has("The server did not list your devices: server error."));
    // An expired token is refreshed.
    app.hub.fault = .{ .match = list_path, .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"synthetic\"}" };
    const asked = app.hub.count(list_path);
    try live.click("Refresh");
    try live.wait(struct {
        fn done(l: *Live) bool {
            return l.app.state.workspace.own_devices.listed_id == null and !l.app.state.workspace.own_devices.wanted;
        }
    }.done);
    try expect(app.hub.count(list_path) > asked);
    // How the account is managed does not change.
    try expectEqual(1, app.hub.count("/auth_metadata"));
}

test "a device is renamed, a failure keeps what was typed, and one that is gone says so" {
    var live: Live = undefined;
    try live.start();
    defer live.app.deinit();
    const app = &live.app;
    const devices = &app.state.workspace.settings.devices;
    try live.show();
    try live.click("Phone");
    try live.click("Rename");
    devices.new_name.set("Work phone");
    app.frame();
    app.hub.fault = .{ .match = "PUT ", .status = "500 Internal Server Error" };
    try live.click("Save");
    try app.waitText("The name was not saved: server error.");
    try expectEqualStrings("Work phone", devices.new_name.text());
    try live.click("Save");
    try live.wait(struct {
        fn done(x: *Live) bool {
            return !x.has("Save") and !x.has("Phone") and x.has("Work phone");
        }
    }.done);
    try expectEqualStrings("{\"display_name\":\"Work phone\"}", try lastBody(&app.hub, "PUT /_matrix/client/v3/devices/PHONE"));

    // The own device has a name too.
    try live.click("Zatrix here");
    try live.click("Rename");
    devices.new_name.set("Desk");
    app.frame();
    try live.click("Save");
    try live.wait(struct {
        fn done(x: *Live) bool {
            return !x.has("Save") and x.has("Desk");
        }
    }.done);

    try live.click("Work phone");
    try live.click("Rename");
    // A list on its way would take the device away together with the field.
    try live.wait(struct {
        fn done(x: *Live) bool {
            const own = &x.app.state.workspace.own_devices;
            return !own.wanted and own.listed_id == null;
        }
    }.done);
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        _ = app.hub.users.orderedRemove("PHONE");
    }
    try live.click("Save");
    try app.waitText("This device no longer exists.");
    try app.waitText("Other devices (1)");
    try expect(!live.has("Work phone") and app.state.session != null);
}

test "removing a device asks first, then for the password until it is right, and reads the list again" {
    var live: Live = undefined;
    try live.start();
    defer live.app.deinit();
    const app = &live.app;
    const ws = &app.state.workspace;
    app.hub.password = "synthetic-uia-password";
    try live.show();
    try live.click("Phone");
    try live.click("Remove…");
    try app.waitText("Remove this device?");
    try expect(live.has("Phone") and live.has("PHONE"));
    app.escape();
    try expect(!ws.remove_devices.isOpen() and ws.settings.is_open);
    try expectEqual(0, app.hub.count(delete_path));

    try live.click("Remove…");
    app.hub.fault = .{ .match = delete_path, .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"synthetic\",\"retry_after_ms\":2500}" };
    try live.click("Remove device");
    try app.waitText("Too many requests. Try again in 3 s.");
    try live.click("Remove device");
    try app.waitText("The server asks for your password first.");
    try expectEqualStrings("{\"devices\":[\"PHONE\"]}", try lastBody(&app.hub, delete_path));
    // Nothing is sent without one.
    const asked = app.hub.count(delete_path);
    try live.click("Remove device");
    try expectEqual(asked, app.hub.count(delete_path));

    try live.click("Password of your account");
    app.tester.typeText("wrong");
    app.frame();
    try live.click("Remove device");
    try expectEqual(0, ws.remove_devices.password.text().len);
    try app.waitText("Wrong password. Enter it again.");

    // The token expires while the user types: the server is asked again, and the session goes on.
    app.hub.fault = .{ .match = delete_path, .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"synthetic\"}" };
    app.state.session.?.refresh_token = app.state.session.?.refresh_token orelse try session_gpa.dupe(u8, "ref-A");
    app.tester.typeText("synthetic-uia-password");
    app.frame();
    try live.click("Remove device");
    try live.wait(struct {
        fn done(l: *Live) bool {
            return l.app.state.workspace.remove_devices.running == null;
        }
    }.done);
    try expect(app.state.session != null and live.has("The server asks for your password first."));
    try expect(!live.has("Wrong password. Enter it again."));

    app.tester.typeText("synthetic-uia-password");
    app.frame();
    app.tester.key(.enter);
    try app.waitText("Other devices (1)");
    try app.waitText("Device removed");
    try expect(!ws.remove_devices.isOpen() and !live.has("Phone") and live.has("Old laptop"));
    try expectEqual(0, app.hub.count("/logout"));
}

test "the dialog removes exactly what it lists, and never this device" {
    var live: Live = undefined;
    try live.start();
    defer live.app.deinit();
    const app = &live.app;
    const ws = &app.state.workspace;
    app.hub.removal_stage = null;
    try live.show();
    // The worker refuses, whoever asks.
    for ([_][]const Text{ &.{"A"}, &.{ "PHONE", "A" } }) |ids| {
        _ = ws.worker.submit(.{ .remove_devices = .{ .device_ids = ids } }) orelse return error.Refused;
        try app.waitText("Action failed: the server did not understand it");
        ws.clearNotice();
        app.frame();
    }
    try expectEqual(0, app.hub.count(delete_path));

    try live.click("Remove all other devices…");
    try app.waitText("Remove 2 devices?");
    for ([_]Text{ "Phone", "PHONE", "Old laptop", "OLD" }) |text| try expect(live.has(text));
    try expect(!live.has("Zatrix here"));
    // One that signs in meanwhile was not agreed to.
    try live.add("TABLET", "Tablet", 0);
    ws.own_devices.wanted = true;
    try live.wait(struct {
        fn done(l: *Live) bool {
            return (l.app.state.workspace.own_devices.devices() orelse return false).len == 4;
        }
    }.done);
    try live.click("Remove 2 devices");
    try app.waitText("Other devices (1)");
    try app.waitText("2 devices removed");
    try expect(live.has("Tablet"));
    try expectEqualStrings("{\"devices\":[\"PHONE\",\"OLD\"]}", try lastBody(&app.hub, delete_path));

    // A dummy stage needs no question.
    app.hub.removal_stage = "m.login.dummy";
    try live.click("Tablet");
    try live.click("Remove…");
    try live.click("Remove device");
    try app.waitText("You are signed in nowhere else.");
    try expect(app.state.session != null);
}

var opened: [512]u8 = undefined;
var opened_len: usize = 0;

fn remember(url: Text) bool {
    @memcpy(opened[0..url.len], url);
    opened_len = url.len;
    return true;
}

test "a server that wants a step in the browser gets one, and goes on after it" {
    const before = MessageText.open_url;
    MessageText.open_url = remember;
    defer MessageText.open_url = before;
    var live: Live = undefined;
    try live.start();
    defer live.app.deinit();
    const app = &live.app;
    try live.show();
    var url: [64]u8 = undefined;
    var page: [192]u8 = undefined;
    const fallback = try std.fmt.bufPrint(&page, "{s}/_matrix/client/v3/auth/m.login.sso/fallback/web?session=uia", .{std.mem.trimEnd(u8, try app.hub.server.baseUrl(&url), "/")});
    for ([_]struct { stage: Text, params: Text, url: Text, device: Text, left: Text }{
        .{ .stage = "m.login.sso", .params = "{}", .url = fallback, .device = "Phone", .left = "Other devices (1)" },
        .{ .stage = "m.oauth", .params = "{\"url\":\"https://account.example/confirm\"}", .url = "https://account.example/confirm", .device = "Old laptop", .left = "You are signed in nowhere else." },
    }) |case| {
        app.hub.removal_stage = case.stage;
        app.hub.removal_params = case.params;
        app.hub.browser_done = false;
        try live.click(case.device);
        try live.click("Remove…");
        try live.click("Remove device");
        try live.click("Open in browser");
        try expectEqualStrings(case.url, opened[0..opened_len]);
        try live.click("Continue");
        try app.waitText("The step in the browser is not finished yet. Finish it there, and then continue.");
        try expectEqualStrings("{\"session\":\"uia\"}", tail: {
            const body = try lastBody(&app.hub, delete_path);
            const at = std.mem.find(u8, body, "\"auth\":").? + "\"auth\":".len;
            break :tail body[at .. body.len - 1];
        });
        app.hub.browser_done = true;
        try live.click("Continue");
        try app.waitText(case.left);
    }
}

test "a server with OAuth 2.0 removes devices on its own page only" {
    const before = MessageText.open_url;
    MessageText.open_url = remember;
    defer MessageText.open_url = before;
    var live: Live = undefined;
    try live.start();
    defer live.app.deinit();
    const app = &live.app;
    app.hub.auth_metadata =
        \\{"issuer":"https://account.example/","authorization_endpoint":"https://account.example/authorize","token_endpoint":"https://account.example/token",
        \\"response_types_supported":["code"],"grant_types_supported":["authorization_code","refresh_token"],"code_challenge_methods_supported":["S256"],
        \\"account_management_uri":"https://account.example/account","account_management_actions_supported":["org.matrix.device_delete"]}
    ;
    try live.show();
    try live.click("Phone");
    try live.click("Remove in browser");
    try expectEqualStrings("https://account.example/account?action=org.matrix.device_delete&device_id=PHONE", opened[0..opened_len]);
    // It does not offer a page for all devices, so its start page has to do.
    try live.click("Manage in browser");
    try expectEqualStrings("https://account.example/account", opened[0..opened_len]);
    for ([_]Text{ "Remove…", "Remove all other devices…" }) |label| try expect(!live.has(label));
    // A name is no business of that page.
    try expect(live.has("Rename"));
    try expectEqual(0, app.hub.count(delete_path));
}

test "each step of a removal is legible in every preset and width" {
    var s: Stage = .{ .page = .removal, .management = .here };
    try s.start();
    defer s.deinit();
    try list(&s, &two_old, &two_old_keys);
    for (0..design.presets.len) |preset| for (sizes) |size| {
        s.preset = preset;
        s.tester.resize(size[0], size[1]);
        s.removal.open(s.known.?.devices, &.{ "PHONE", "OLD" });
        s.frame();
        for ([_]Text{ "Remove 2 devices?", "Phone", "PHONE", "Old laptop", "OLD", "Cancel", "Remove 2 devices" }) |text| try s.fits(text);
        s.removal.stage = .password;
        s.frame();
        for ([_]Text{ "The server asks for your password first.", "Account password", "Phone", "Remove 2 devices" }) |text| try s.fits(text);
        s.removal.password.set("synthetic");
        s.removal.stage = .browser;
        s.frame();
        for ([_]Text{ "Open in browser", "Cancel", "Continue" }) |text| try s.fits(text);
        s.removal.stage = .unsupported;
        s.frame();
        try s.fits("This server asks for a step that Zatrix does not support. Remove them in another Matrix client, or on the website of your homeserver.");
        try expect(!s.tester.hasText("Remove 2 devices"));
        try s.click("Cancel");
        try expect(!s.removal.isOpen() and s.removal.password.text().len == 0 and s.removal.password.buf.capacity == 0);
    };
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
        // Wait for one-shot Devices page queries (server list, account info, and initial crypto
        // setup check) to finish so banners above "Sign out…" cannot shift it mid-click.
        for (0..4000) |_| {
            app.frame();
            const d = &ws.own_devices;
            const s = &ws.setup;
            const ready = !d.wanted and d.listed_id == null and d.account_id == null and !d.is_stale and
                (!Inbox.Crypto.enabled or (d.checked() != null and s.identity_id == null and s.keys_id == null and s.backup_id == null and s.step() != .checking));
            if (ready) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.Busy;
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
        .{ .qr_scanned, "Your code was scanned", "Yes, it worked", "No, cancel" },
        .{ .qr_reciprocated, "Waiting for the other side", null, "Cancel" },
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

    // A code to scan or to enter, beside the emojis.
    for (sizes) |size| {
        s.tester.resize(size[0], size[1]);
        var flow = flowIn(.ready);
        flow.can_show_qr = true;
        flow.can_scan_qr = true;
        s.worker.verifications.items = &.{flow};
        defer s.worker.verifications.items = &.{};
        const before = s.worker.actions.items.len;
        s.verification.show("flow");
        s.frame();
        s.frame();
        // Asked for once.
        try expectEqual(before + 1, s.worker.actions.items.len);
        try expect(s.worker.actions.items[before].request == .verification_qr);
        s.verification.running = null;
        s.verification.code = QrView.Code.init(std.heap.c_allocator, "MATRIX synthetic") catch null;
        s.frame();
        try s.fits("Compare emojis");
        if (Inbox.Crypto.enabled) try s.fits("Copy as text");
        try s.click("Enter a code…");
        try s.fits("Use code");
        try s.fits("Choose file…");
        // Typing and pasting never move the text, and what was entered goes with the dialog.
        const entry = &s.verification.entry.text;
        try expect(entry.secret and entry.buf.capacity >= 4096);
        entry.set("synthetic");
        _ = s.tester.shortcut(.{ .key = ui.Shortcut.escape });
        s.frame();
        try expect(!s.verification.is_open);
        try expect(std.mem.find(u8, entry.buf.allocatedSlice(), "synthetic") == null);
        // The code is a secret until the flow is over, whether the dialog is open or not.
        try expectEqual(Inbox.Crypto.enabled, s.verification.code != null);
        for ([_]bool{ false, true }) |is_open| {
            s.verification.is_open = is_open;
            s.verification.code = QrView.Code.init(std.heap.c_allocator, "MATRIX synthetic") catch null;
            entry.set("synthetic");
            flow.phase = if (is_open) .cancelled else .done;
            s.worker.verifications.items = &.{flow};
            s.frame();
            try expectEqual(null, s.verification.code);
            try expectEqualStrings("", entry.text());
        }
        s.verification.deinit();
    }

    // Each button sends its step once.
    for ([_]struct { Flow.Phase, Text, Inbox.Crypto.VerificationAction }{
        .{ .received, "Accept", .accept_request },
        .{ .received, "Decline", .cancel },
        .{ .ready, "Compare emojis", .start_sas },
        .{ .start_received, "Compare emojis", .accept_sas },
        .{ .keys_exchanged, "They match", .confirm },
        .{ .keys_exchanged, "They don't match", .mismatch },
        .{ .qr_scanned, "Yes, it worked", .confirm_scanning },
        .{ .qr_scanned, "No, cancel", .cancel },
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

    // Somebody else is named, and by their ID too once the user is to vouch for it.
    var other = flowIn(.received);
    other.is_self_verification = false;
    other.other_user_id = "@bob:matrix.test";
    s.worker.verifications.items = &.{other};
    defer s.worker.verifications.items = &.{};
    s.frame();
    try s.has("Verification request from bob");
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
            .{ "Account", "Offline UI preview account" },
            .{ "Encryption", "Sign in to verify devices and recover encrypted messages." },
            .{ "Devices", "Sign in to see your devices and verify them." },
        }) |page| {
            tester.ctx.changed = true;
            tester.settle(0.2);
            try tester.clickText(page[0]);
            tester.settle(0.2);
            for ([_]Text{ "Offline UI preview account", "Sign in to verify devices and recover encrypted messages.", "Sign in to see your devices and verify them." }) |text| {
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
