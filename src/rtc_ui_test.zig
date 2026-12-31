//! The views of a call, without a window, in every theme and from the smallest size to a large one.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const i18n = @import("i18n.zig");
const contracts = @import("calls/RtcContracts.zig");
const Dialog = @import("ui/Dialog.zig");
const Integration = @import("calls/RtcIntegration.zig");
const RtcGrid = @import("ui/RtcGrid.zig");
const RtcMembership = @import("client/RtcMembership.zig");
const RtcMiniBar = @import("ui/RtcMiniBar.zig");
const RtcSession = @import("calls/RtcSession.zig");
const badge = Integration.RtcRoomBadge;
const rtc = contracts.rtc;
const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Text = []const u8;

const header_h: f32 = 52;
const sizes = [_][2]f32{ .{ 375, 640 }, .{ 700, 600 }, .{ 1040, 720 }, .{ 1440, 900 } };
const room: RtcSession.Room = .{ .id = "!r:x", .name = "Weekly planning with the whole design team", .encryption = .none };

/// A stand-in for the workspace: a header, a room or a page with a composer, the bar, and a dialog.
const Page = struct {
    fake: contracts.FakeSfuEngine = .{ .allocator = gpa },
    host: Integration.Host = undefined,
    tester: ui.Tester = undefined,
    preset: usize = 0,
    locale: i18n.Locale = .en,
    now: u64 = 1_000_000,
    room: RtcSession.Room = room,
    /// The page that is open. Null is one without a call.
    shown: ?Text = "!r:x",
    dialog: bool = false,
    cancelled: bool = false,
    composer: ui.TextBuffer = .{},

    fn start(self: *Page, size: [2]f32) !void {
        self.host = .init(gpa, io, self.fake.engine(), "@me:x", "DEV");
        try self.tester.init(gpa, .init(self, draw), .{ .width = size[0], .height = size[1], .shared = try .process() });
        self.frame();
    }

    fn deinit(self: *Page) void {
        self.tester.deinit();
        self.host.deinit();
        self.composer.deinit();
        self.fake.deinit();
    }

    fn draw(self: *Page, c: *ui.Context) void {
        var sys = design.presets[self.preset];
        sys.locale = self.locale;
        sys.apply(c);
        self.host.update(self.now);
        const page = ui.div(c).column().sizeFull().bg(sys.tokens.surface);
        {
            const header = ui.div(c).row().wFull().h(header_h).px(12).itemsCenter();
            ui.text(c, "Header", .{});
            header.end();
        }
        const body = ui.div(c).column().wFull().grow();
        if (self.shown != null) {
            if (self.host.viewRoom(c, sys, self.room, null, self.now)) {
                self.cancelled = true;
                self.shown = null;
            }
        } else {
            ui.spacer(c);
            _ = design.composer(c, sys, &self.composer, sys.t("Message"), 14);
        }
        body.end();
        if (self.host.viewBar(c, sys, self.shown, header_h, self.now)) |id| self.shown = id;
        page.end();
        if (self.dialog) {
            var dialog: Dialog = .begin(c, sys, .{ .key = "test-dialog", .title = "Settings" });
            dialog.footer(c, sys);
            dialog.end();
            if (dialog.closed) self.dialog = false;
        }
    }

    fn frame(self: *Page) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.2);
    }

    fn elements(self: *Page) []const ui.access.Element {
        var found: std.ArrayList(ui.access.Element) = .empty;
        ui.access.tree(&self.tester.ctx, self.tester.ctx.alloc(), &found) catch return &.{};
        return found.items;
    }

    fn find(self: *Page, label: Text) ?ui.access.Element {
        for (self.elements()) |element| if (std.mem.eql(u8, element.label, label)) return element;
        return null;
    }

    fn press(self: *Page, label: Text) !void {
        const rect = (self.find(label) orelse {
            std.debug.print("missing: {s}\n", .{label});
            for (self.elements()) |element| std.debug.print("  {t} {s}\n", .{ element.role, element.label });
            return error.MissingButton;
        }).rect;
        self.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.frame();
    }

    /// Everything a user can press is inside of the window, has a name and is not on top of another one.
    fn expectReachable(self: *Page) !void {
        const size = self.tester.ctx.size;
        const all = self.elements();
        for (all, 0..) |element, index| {
            if (element.role != .button and element.role != .checkbox) continue;
            const r = element.rect;
            errdefer std.debug.print("{s} at {d:.0},{d:.0} {d:.0}x{d:.0} in {d:.0}x{d:.0}\n", .{ element.label, r.x, r.y, r.w, r.h, size.w, size.h });
            try expect(element.label.len > 0);
            try expect(r.w > 0 and r.h > 0);
            try expect(r.x >= -0.5 and r.x + r.w <= size.w + 0.5);
            for (all[0..index]) |other| {
                if (other.role != .button and other.role != .checkbox) continue;
                const o = other.rect;
                try expect(r.x + r.w <= o.x + 0.5 or o.x + o.w <= r.x + 0.5 or r.y + r.h <= o.y + 0.5 or o.y + o.h <= r.y + 0.5);
            }
        }
    }

    fn expectItalian(self: *Page) !void {
        for (self.elements()) |element| for (i18n.all) |entry| {
            if (!std.mem.eql(u8, entry.source, element.label) or std.mem.eql(u8, entry.italian, element.label)) continue;
            std.debug.print("English: {s}\n", .{element.label});
            return error.NotTranslated;
        };
    }

    fn connect(self: *Page) !void {
        const session = &self.host.session;
        if (session.machine.state == .idle) try session.open(self.room, self.now);
        session.join(self.now);
        while (try session.takeTask(self.now)) |next| {
            var task = next;
            defer task.deinit();
            const result: RtcSession.Result = switch (task.job) {
                .discover => .{ .discovered = .{ .found = .{ .source = .stable, .features = .{ .delayed = .stable }, .transports = try rtc.parseWellKnownFoci(gpa, "{\"m.rtc_foci\":[{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.example.org\"}]}") } } },
                .authorize => .{ .authorized = .{ .credentials = .{ .url = try gpa.dupe(u8, "wss://sfu.example.org"), .jwt = try gpa.dupe(u8, "the.jwt") } } },
                .membership => |job| .{ .membership = if (job.op == .schedule) .{ .scheduled = RtcMembership.DelayId.from("d").? } else .ok },
            };
            session.complete(task.id, result, self.now);
        }
        try self.fake.say(.{ .connection = .{ .session = session.media, .state = .connected } });
        self.frame();
        try expectEqual(.connected, session.machine.state);
    }

    const names = [_]Text{ "@u0:x:D", "@u1:x:D", "@u2:x:D", "@u3:x:D", "@u4:x:D", "@u5:x:D", "@u6:x:D", "@u7:x:D", "@u8:x:D", "@u9:x:D", "@ua:x:D", "@ub:x:D", "@uc:x:D", "@ud:x:D", "@ue:x:D", "@uf:x:D", "@ug:x:D", "@uh:x:D", "@ui:x:D", "@uj:x:D", "@uk:x:D", "@ul:x:D", "@um:x:D", "@un:x:D", "@uo:x:D" };

    /// `count` others with a camera and a microphone.
    fn others(self: *Page, count: usize) !void {
        for (names[0..count], 1..) |name, number| {
            try self.host.session.roster.setState(name, &.{.{ .mode = .legacy_state, .sender = name[0..5], .device_id = "D", .member_id = name, .slot_id = contracts.names.room_slot, .created_ts = self.now, .expires_ms = std.time.ms_per_hour, .transports = &.{} }}, self.now);
            if (self.host.session.media == 0) continue;
            for ([_]contracts.MediaEngine.TrackKind{ .camera, .microphone }, 0..) |kind, offset| {
                try self.fake.say(.{ .track_added = .{ .session = self.host.session.media, .track = 2 * number + offset, .kind = kind, .participant = name } });
            }
        }
        self.frame();
        self.frame();
    }

    fn cameras(self: *Page) usize {
        var found: usize = 0;
        for (names) |name| found += @intFromBool(self.fake.sends(name, .camera));
        return found;
    }
};

test "rtc_ui: the lobby and the grid fit every window and theme" {
    for (0..design.presets.len) |preset| for (sizes) |size| {
        var page: Page = .{ .preset = preset };
        try page.start(size);
        defer page.deinit();
        page.fake.say(.{ .devices = &.{
            .{ .kind = .microphone, .id = "m1", .name = "Built-in microphone with a very long name from its maker", .is_default = true },
            .{ .kind = .microphone, .id = "m2", .name = "Headset" },
            .{ .kind = .camera, .id = "c1", .name = "Camera" },
        } }) catch unreachable;
        page.frame();
        try page.others(3);
        try page.expectReachable();
        try expect(page.find("Join") != null);
        try expect(page.tester.hasText("3 in the call"));
        try page.press("Microphone: Built-in microphone with a very long name from its maker");
        try page.press("Headset");
        try std.testing.expectEqualStrings("m2", page.host.session.selectedDevice(.microphone).?.id);

        try page.connect();
        try page.others(3);
        try page.expectReachable();
        for ([_]Text{ "Mute the microphone", "Turn the camera on", "Share the screen", "Choose the devices", "Leave the call" }) |label| {
            const rect = (page.find(label) orelse return error.MissingButton).rect;
            // Never under the edge, as there is nothing to scroll.
            try expect(rect.y + rect.h <= size[1] + 0.5);
        }
        for ([_]Text{ "You", "u0", "u1", "u2" }) |name| try expect(page.find(name) != null);
        try page.press("Mute the microphone");
        try expect(!page.fake.enabled.contains(.microphone));
        try expect(page.find("You, muted") != null);
        try page.press("Choose the devices");
        try page.expectReachable();
    };
}

test "rtc_ui: the call fits in Italian too, and says nothing in English" {
    for (sizes) |size| {
        var page: Page = .{ .locale = .it };
        try page.start(size);
        defer page.deinit();
        try page.others(3);
        try page.expectReachable();
        try page.expectItalian();
        for ([_]Text{ "Entra", "Annulla", "Entra con il microfono attivo" }) |label| try expect(page.find(label) != null);
        try expect(page.tester.hasText("3 in chiamata"));
        try page.connect();
        try page.others(3);
        try page.expectReachable();
        try page.expectItalian();
        for ([_]Text{ "Disattiva il microfono", "Accendi la videocamera", "Condividi lo schermo", "Scegli i dispositivi", "Esci dalla chiamata" }) |label| {
            const rect = (page.find(label) orelse return error.MissingButton).rect;
            try expect(rect.y + rect.h <= size[1] + 0.5);
        }
        page.shown = null;
        page.host.leaveRoom(page.now);
        page.frame();
        try page.expectReachable();
        try page.expectItalian();
        try page.press("Esci dalla chiamata");
        try expect(page.host.session.machine.state != .connected);
    }
}

test "rtc_ui: nothing starts in the lobby before the user asks for it" {
    var page: Page = .{};
    try page.start(sizes[2]);
    defer page.deinit();
    try expectEqual(1, page.fake.commands.items.len);
    try expectEqual(1, page.fake.count(.enumerate));
    try page.press("Show what my camera sees (only to me)");
    try expect(page.fake.previewing);
    try page.fake.say(.{ .track_added = .{ .session = 0, .track = 9, .kind = .camera, .is_local = true } });
    page.frame();
    page.frame();
    try expect(page.fake.leases() > 0);
    try expectEqual(null, try page.host.session.takeTask(page.now));
    try page.press("Cancel");
    try expect(!page.fake.previewing);
    page.frame();
    page.frame();
    try expectEqual(0, page.fake.leases());
    try expectEqual(0, page.fake.count(.connect_sfu));
}

test "rtc_ui: an encrypted room says why there is no call, and Join does nothing" {
    for (sizes) |size| {
        var page: Page = .{};
        page.room.encryption = .encrypted;
        try page.start(size);
        defer page.deinit();
        try expect(page.tester.containsText("end-to-end encryption"));
        const join = page.find("Join").?;
        try expect(!join.enabled);
        try page.press("Join");
        try expectEqual(.preview, page.host.session.machine.state);
        try expectEqual(null, try page.host.session.takeTask(page.now));
        // There is nothing to choose for a call that cannot be.
        try expectEqual(null, page.find("Join with the camera on"));
        try page.press("Cancel");
        try expect(page.cancelled);
    }
}

test "rtc_ui: only the people on this page of the grid send pictures" {
    for (sizes) |size| {
        var page: Page = .{};
        try page.start(size);
        defer page.deinit();
        try page.connect();
        try page.others(Page.names.len);
        const shown = page.cameras();
        try expect(shown > 0 and shown < Page.names.len);
        try expect(shown <= 16);
        // Everybody is heard.
        for (Page.names) |name| try expect(page.fake.sends(name, .microphone));
        try expect(page.fake.sends(Page.names[0], .camera));
        try page.press("More people");
        page.frame();
        try expect(!page.fake.sends(Page.names[0], .camera));
        try expect(page.cameras() > 0);
        try page.expectReachable();
        // Nobody looks at any of them.
        page.shown = null;
        page.host.leaveRoom(page.now);
        page.frame();
        page.frame();
        try expectEqual(0, page.cameras());
        try expect(page.fake.sends(Page.names[0], .microphone));
        try expectEqual(0, page.fake.leases());
    }
}

test "rtc_ui: a shared screen is the largest tile, and who speaks is marked" {
    for (sizes) |size| {
        var page: Page = .{};
        try page.start(size);
        defer page.deinit();
        try page.connect();
        try page.others(3);
        const session = page.host.session.media;
        try page.fake.say(.{ .track_added = .{ .session = session, .track = 90, .kind = .screen, .participant = Page.names[1] } });
        try page.fake.say(.{ .active_speakers = .{ .session = session, .speakers = &.{.{ .participant = Page.names[2], .level = 60 }} } });
        page.frame();
        page.frame();
        const screen = page.find("Screen of u1").?.rect;
        const person = page.find("You").?.rect;
        try expect(screen.w * screen.h > 2 * person.w * person.h);
        try expect(page.fake.sends(Page.names[1], .screen));
        try expect(page.host.session.roster.summary().has_screen_share);
        try expect(page.find("u2, speaking") != null);
        try page.expectReachable();
    }
}

test "rtc_ui: a stranger on the call server is a visible warning, and not a tile" {
    for (sizes) |size| {
        var page: Page = .{};
        try page.start(size);
        defer page.deinit();
        try page.connect();
        try page.others(9);
        try page.fake.say(.{ .track_added = .{ .session = page.host.session.media, .track = 90, .kind = .screen, .participant = Page.names[1] } });
        try page.fake.say(.{ .track_added = .{ .session = page.host.session.media, .track = 70, .kind = .camera, .participant = "@evil:y:PC" } });
        page.frame();
        page.now += 3_000;
        page.frame();
        page.frame();
        try expect(page.tester.containsText("who is not in this call"));
        // The warning takes its room from the tiles. What is under the edge would be cut off.
        const leave = page.find("Leave the call") orelse return error.MissingButton;
        try expectEqual(44, @round(leave.rect.h));
        for (page.elements()) |element| try expect(std.mem.find(u8, element.label, "evil") == null);
        try expect(!page.fake.sends("@evil:y:PC", .camera));
        try page.expectReachable();
    }
}

test "rtc_ui: the small bar stays with the call through every page, and lets dialogs and the composer be" {
    for (0..design.presets.len) |preset| for (sizes) |size| {
        var page: Page = .{ .preset = preset };
        try page.start(size);
        defer page.deinit();
        try page.connect();
        try page.others(2);
        try expectEqual(null, page.find("Return to the call in Weekly planning with the whole design team, 2 in the call"));
        page.shown = null;
        page.host.leaveRoom(page.now);
        page.frame();
        const back = "Return to the call in Weekly planning with the whole design team, 2 in the call";
        try page.expectReachable();
        const bar = page.find(back).?.rect;
        try expect(bar.y >= header_h);
        try expect(bar.y + RtcMiniBar.height < size[1] / 2);
        try page.press("Mute the microphone");
        try expect(!page.fake.enabled.contains(.microphone));
        // The composer still gets the keys.
        page.composer.focus();
        page.frame();
        page.tester.typeText("hello");
        page.frame();
        try std.testing.expectEqualStrings("hello", page.composer.text());
        // Behind a dialog it is out of reach.
        page.dialog = true;
        page.frame();
        page.tester.click(bar.x + 20, bar.y + 10);
        page.frame();
        try expectEqual(null, page.shown);
        page.dialog = false;
        page.frame();

        // Another call room does not end this call.
        page.room = .{ .id = "!other:x", .name = "Other", .encryption = .none };
        page.shown = "!other:x";
        page.frame();
        try expect(page.tester.containsText("Leave the call in Weekly planning"));
        try expect(page.host.session.isIn("!r:x"));
        page.room = room;
        try page.press(back);
        try expectEqual(.connected, page.host.session.machine.state);
        try expect(page.find("Share the screen") != null);
        page.shown = null;
        page.frame();
        try page.press("Leave the call");
        try expectEqual(null, page.fake.connected);
        try expectEqual(null, page.find(back));
    };
}

test "rtc_ui: the badge shows a number only for a call that somebody is in" {
    const Badges = struct {
        fn draw(_: *@This(), c: *ui.Context) void {
            const sys = design.presets[0];
            sys.apply(c);
            const list = ui.div(c).column();
            defer list.end();
            badge.mark(c, sys, 16);
            badge.view(c, sys, .{ .participant_count = null });
            badge.view(c, sys, .{ .participant_count = 0 });
            badge.view(c, sys, .{ .participant_count = 3, .device_count = 5 });
            badge.view(c, sys, .{ .participant_count = 4, .joined_locally = true });
        }
    };
    var badges: Badges = .{};
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&badges, Badges.draw), .{ .width = 300, .height = 200, .shared = try .process() });
    defer tester.deinit();
    tester.settle(0.2);
    try expect(tester.hasText("3"));
    try expect(tester.hasText("4"));
    try expect(!tester.hasText("0"));
    var found: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&tester.ctx, tester.ctx.alloc(), &found);
    try expectEqual(3, found.items.len);
    try std.testing.expectEqualStrings("Voice and video room", found.items[0].label);
    try std.testing.expectEqualStrings("4 in the call, with you", found.items[2].label);
}

test "rtc_ui: the sidebar dock shows call status and controls above the user bar" {
    const Sidebar = struct {
        fake: contracts.FakeSfuEngine = .{ .allocator = gpa },
        host: Integration.Host = undefined,
        tester: ui.Tester = undefined,
        now: u64 = 1_000_000,
        width: f32 = 280,
        returned: ?Text = null,

        fn draw(self: *@This(), c: *ui.Context) void {
            const sys = design.presets[0];
            sys.apply(c);
            self.host.update(self.now);
            const side = ui.div(c).column().w(self.width).hFull().bg(sys.tokens.surface_low);
            defer side.end();
            ui.spacer(c);
            if (self.host.viewDock(c, sys, self.width, self.now)) |id| self.returned = id;
            design.hLine(c, sys.tokens.outline_variant);
            const user = ui.div(c).row().wFull().h(48).px(8).itemsCenter();
            ui.text(c, "Account", .{});
            user.end();
        }
    };
    var sidebar: Sidebar = .{};
    sidebar.host = .init(gpa, io, sidebar.fake.engine(), "@me:x", "DEV");
    defer sidebar.host.deinit();
    defer sidebar.fake.deinit();
    try sidebar.tester.init(gpa, .init(&sidebar, Sidebar.draw), .{ .width = 280, .height = 600, .shared = try .process() });
    defer sidebar.tester.deinit();

    const session = &sidebar.host.session;
    try session.open(room, sidebar.now);
    session.join(sidebar.now);
    while (try session.takeTask(sidebar.now)) |next| {
        var task = next;
        defer task.deinit();
        const result: RtcSession.Result = switch (task.job) {
            .discover => .{ .discovered = .{ .found = .{ .source = .stable, .features = .{ .delayed = .stable }, .transports = try rtc.parseWellKnownFoci(gpa, "{\"m.rtc_foci\":[{\"type\":\"livekit\",\"livekit_service_url\":\"https://jwt.example.org\"}]}") } } },
            .authorize => .{ .authorized = .{ .credentials = .{ .url = try gpa.dupe(u8, "wss://sfu.example.org"), .jwt = try gpa.dupe(u8, "the.jwt") } } },
            .membership => |job| .{ .membership = if (job.op == .schedule) .{ .scheduled = RtcMembership.DelayId.from("d").? } else .ok },
        };
        session.complete(task.id, result, sidebar.now);
    }
    try sidebar.fake.say(.{ .connection = .{ .session = session.media, .state = .connected } });
    sidebar.tester.settle(0.2);

    const user_rect = sidebar.tester.findText("Account").?;
    const findEl = struct {
        fn of(t: *ui.Tester, label: Text) ?ui.access.Element {
            var elems: std.ArrayList(ui.access.Element) = .empty;
            ui.access.tree(&t.ctx, t.ctx.alloc(), &elems) catch return null;
            for (elems.items) |el| if (std.mem.eql(u8, el.label, label)) return el;
            return null;
        }
    }.of;
    const mute = findEl(&sidebar.tester, "Mute the microphone") orelse return error.MissingButton;
    const camera = findEl(&sidebar.tester, "Turn the camera on") orelse return error.MissingButton;
    const leave = findEl(&sidebar.tester, "Leave the call") orelse return error.MissingButton;
    // Everything sits on a single row above the user dock.
    try expect(mute.rect.y > 300 and mute.rect.y + mute.rect.h <= user_rect.y + 4);
    try expect(@abs(mute.rect.y - leave.rect.y) < 1 and @abs(mute.rect.y - camera.rect.y) < 1);

    // Narrow sidebar folds camera and screen share into the compact overflow menu.
    sidebar.width = 210;
    sidebar.tester.resize(210, 600);
    sidebar.tester.settle(0.2);
    try expect(findEl(&sidebar.tester, "Turn the camera on") == null);
    const more = findEl(&sidebar.tester, "Call controls") orelse return error.MissingButton;
    sidebar.tester.click(more.rect.x + more.rect.w / 2, more.rect.y + more.rect.h / 2);
    sidebar.tester.settle(0.2);
    const cam_item = findEl(&sidebar.tester, "Turn the camera on") orelse return error.MissingButton;
    sidebar.tester.click(cam_item.rect.x + cam_item.rect.w / 2, cam_item.rect.y + cam_item.rect.h / 2);
    sidebar.tester.settle(0.2);
    try expect(session.camera);

    const mute_now = findEl(&sidebar.tester, "Mute the microphone") orelse return error.MissingButton;
    sidebar.tester.click(mute_now.rect.x + mute_now.rect.w / 2, mute_now.rect.y + mute_now.rect.h / 2);
    sidebar.tester.settle(0.2);
    try expect(!session.microphone);
    const leave_now = findEl(&sidebar.tester, "Leave the call") orelse return error.MissingButton;
    sidebar.tester.click(leave_now.rect.x + leave_now.rect.w / 2, leave_now.rect.y + leave_now.rect.h / 2);
    sidebar.tester.settle(0.2);
    try expect(session.machine.state != .connected);
}
