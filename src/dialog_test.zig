//! The dialogs over the workspace and the menu that opens them, in the preview and against the
//! loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const design = @import("design.zig");
const Workspace = @import("Workspace.zig");
const Settings = @import("ui/Settings.zig");
const SettingsItems = @import("ui/SettingsItems.zig");
const App = @import("moderation_test.zig").App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const space = "!space:matrix.test";
const close_label = "Close (Escape)";

/// The workspace with the sample rooms, without a server.
const Preview = struct {
    state: desktop.State,
    tester: ui.Tester,

    fn start(self: *Preview, w: f32, h: f32) !void {
        self.state = .{ .io = io, .preview = true };
        try self.tester.init(std.testing.allocator, self.state.uiView(), .{ .width = w, .height = h });
        self.frame();
    }

    fn deinit(self: *Preview) void {
        self.tester.deinit();
        self.state.deinit();
    }

    fn frame(self: *Preview) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.2);
    }

    fn click(self: *Preview, label: Text) !void {
        try press(&self.tester, label);
    }

    fn shortcut(self: *Preview, s: ui.Shortcut) void {
        _ = self.tester.shortcut(s);
        self.frame();
    }
};

const escape: ui.Shortcut = .{ .key = ui.Shortcut.escape };
const settings_key: ui.Shortcut = .{ .key = ',', .cmd = true };

/// What a screen reader finds under the label, which nothing behind a dialog is.
fn find(t: *ui.Tester, label: Text) ?ui.access.Element {
    var elements: std.ArrayList(ui.access.Element) = .empty;
    ui.access.tree(&t.ctx, t.ctx.alloc(), &elements) catch return null;
    for (elements.items) |element| if (std.mem.eql(u8, element.label, label)) return element;
    return null;
}

fn press(t: *ui.Tester, label: Text) !void {
    const rect = (find(t, label) orelse {
        std.debug.print("missing: {s}\n", .{label});
        return error.MissingButton;
    }).rect;
    t.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    t.settle(0.2);
}

fn isShown(t: *ui.Tester, label: Text) bool {
    return find(t, label) != null;
}

fn wait(app: *App, comptime ready: fn (*App) bool) !void {
    for (0..2000) |_| {
        app.frame();
        if (ready(app)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn openSpace(ws: *Workspace, id: Text) !void {
    if (ws.space_id) |old| std.heap.c_allocator.free(old);
    ws.space_id = try std.heap.c_allocator.dupe(u8, id);
    ws.main_view = .space_overview;
}

fn addSpace(app: *App, levels: Text) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = space, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(space, "m.room.create", "", bob, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(space, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(space, "m.room.power_levels", "", bob, levels);
    try app.hub.setState(space, "m.room.name", "", bob, "{\"name\":\"Garden\"}");
    try wait(app, struct {
        fn ready(x: *App) bool {
            const spaces = x.state.workspace.worker.rooms.spaces;
            return spaces.len > 0 and std.mem.eql(u8, spaces[0].title, "Garden");
        }
    }.ready);
}

test "the settings open over the conversation in every theme and width, and give it back" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    const t = &p.tester;
    // The page of a room, in a narrow window too.
    ws.show_room = true;
    const room = try std.testing.allocator.dupe(u8, ws.selected.?);
    defer std.testing.allocator.free(room);
    ws.draftFor(room).?.set("half a sentence");
    for (0..design.presets.len) |preset| for ([_][2]f32{ .{ 1440, 900 }, .{ 1040, 720 }, .{ 700, 600 }, .{ 375, 560 } }) |size| {
        p.state.gallery.preset = preset;
        t.resize(size[0], size[1]);
        const Way = enum { button, escape, beside, done, toggle };
        for (std.enums.values(Way)) |way| {
            p.shortcut(settings_key);
            try expect(ws.settings.is_open and ws.main_view == .timeline);
            // All of it is in the window.
            for ([_]Text{ close_label, "Close", "Reset appearance…", "Appearance", "Privacy" }) |label| {
                const rect = (find(t, label) orelse return error.Missing).rect;
                try expect(rect.x >= 0 and rect.y >= 0 and rect.x + rect.w <= size[0] and rect.y + rect.h <= size[1]);
            }
            // The conversation is still there, and nothing of it can be reached.
            try expect(t.containsText("compare both versions"));
            try expect(!isShown(t, if (size[0] < design.space.compact_breakpoint) "Media and files" else "More about this room"));
            try p.click("Shortcuts");
            try expect(t.hasText("Settings / Keyboard shortcuts"));
            try p.click("Appearance");
            switch (way) {
                .button => try p.click(close_label),
                .escape => p.shortcut(escape),
                .beside => {
                    t.click(3, 3);
                    t.settle(0.2);
                },
                .done => try p.click("Close"),
                .toggle => p.shortcut(settings_key),
            }
            try expect(!ws.settings.is_open and ws.main_view == .timeline);
            try expectEqualStrings(room, ws.selected.?);
            try expectEqualStrings("half a sentence", ws.draftFor(room).?.text());
            try expect(isShown(t, if (size[0] < design.space.compact_breakpoint) "Media and files" else "More about this room"));
        }
    };
}

test "the settings keep the page behind them, and every way there opens them" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    ws.main_view = .notifications;
    p.frame();
    try p.click("Settings (Ctrl+,)");
    try expect(ws.settings.is_open and ws.main_view == .notifications);
    p.shortcut(escape);
    // The next one is for the page.
    try expect(!ws.settings.is_open and ws.main_view == .notifications);
    p.shortcut(escape);
    try expectEqual(.timeline, ws.main_view);

    p.shortcut(.{ .key = 'p', .cmd = true, .shift = true });
    try p.tester.clickText("Open settings");
    p.frame();
    try expect(ws.settings.is_open and !ws.command_palette_open);
    // What goes somewhere else takes their place.
    p.shortcut(.{ .key = 'k', .cmd = true });
    try expect(!ws.settings.is_open and ws.quick_switcher_open);
    p.shortcut(escape);

    try p.click("Account, alex, Preview");
    try p.click("Edit profile");
    try expect(ws.settings.is_open and ws.settings.tab == .account);
    try expect(!p.tester.hasText("Connection details"));
}

/// The whole text shows in the part of the settings that scrolls, unlike what `hasText` finds.
fn inView(t: *ui.Tester, text: Text) bool {
    for (t.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
        var at = node.parent;
        while (at != 0 and !t.ctx.node(at).style.scroll) at = t.ctx.node(at).parent;
        if (at == 0) continue;
        const box = t.ctx.node(at).rect;
        if (node.rect.y >= box.y and node.rect.y + node.rect.h <= box.y + box.h and node.rect.x >= box.x and node.rect.x + node.rect.w <= box.x + box.w + 0.5) return true;
    }
    return false;
}

fn lookFor(t: *ui.Tester, settings: *Settings, term: Text) void {
    settings.query.set(term);
    t.ctx.changed = true;
    t.settle(0.2);
}

test "the search of the settings finds one by its name, changes it there, and leads to its page" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const t = &p.tester;
    const settings = &p.state.workspace.settings;
    for ([_]f32{ 1040, 375 }) |w| {
        t.resize(w, 720);
        settings.tab = .privacy;
        p.shortcut(settings_key);
        try p.click("Search settings");
        t.typeText("tExT siz");
        p.frame();
        // The results take the place of the page.
        try expect(!t.hasText("Send read receipts") and !isShown(t, "Time zone, Chat"));
        const before = p.state.workspace.customization.font_scale;
        try p.click("Larger text");
        try expect(p.state.workspace.customization.font_scale > before);
        p.state.workspace.customization.font_scale = before;
        p.frame();
        // It is far down on its page.
        try p.click("Text size, Appearance");
        try expect(settings.tab == .appearance and inView(t, "Text size") and !inView(t, "Theme"));

        lookFor(t, settings, "read receipts");
        try p.click("Send read receipts");
        try expect(!settings.send_read_receipts and settings.tab == .appearance);
        try p.click("Send read receipts");
        lookFor(t, settings, "clock");
        try p.tester.clickText("12 hours");
        try expectEqual(.h12, p.state.workspace.customization.chat.clock.hours);
        p.state.workspace.customization.chat.clock.hours = .h24;

        // Enter takes the first one.
        settings.query.set("");
        p.frame();
        try p.click("Search settings");
        t.typeText("zone");
        p.frame();
        t.key(.enter);
        p.frame();
        try expect(settings.tab == .chat and inView(t, "Time zone"));

        try p.click("Search settings");
        t.typeText("qqq");
        p.frame();
        try expect(t.hasText("No matches"));
        t.key(.enter);
        p.frame();
        try expect(settings.tab == .chat and t.hasText("No matches"));
        // Other results start at the top.
        lookFor(t, settings, "a");
        try expect(isShown(t, "Settings / Appearance"));
        for (0..5) |_| t.scroll(w / 2 + 100, 500, -400);
        t.settle(0.5);
        try expect(!isShown(t, "Settings / Appearance"));
        lookFor(t, settings, "ap");
        try expect(isShown(t, "Settings / Appearance"));
        // The warning about encrypted rooms goes with their switch.
        lookFor(t, settings, "encrypted rooms");
        try expect(t.hasText("Your homeserver opens those pages too, and so learns the links that are encrypted otherwise."));
        // Escape ends the search first, and then the dialog.
        p.shortcut(escape);
        try expect(settings.is_open and t.hasText("Time zone"));
        p.shortcut(escape);
        try expect(!settings.is_open);
    }

    // In the language that shows.
    settings.language = .it;
    p.shortcut(settings_key);
    try p.click("Cerca nelle impostazioni");
    t.typeText("fuso");
    p.frame();
    try expect(isShown(t, "Fuso orario, Chat"));
}

test "the search of the settings leads to each of them, and next to what does not show now" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const t = &p.tester;
    const settings = &p.state.workspace.settings;
    // A saved theme may have the name of a setting.
    try expect(settings.themes.put(@import("design.zig").Palette.Named.init("Text size", design.presets[0].palette()).?));
    settings.show_link_previews = false;
    settings.system_notifications = .unavailable;
    p.shortcut(settings_key);
    for (&SettingsItems.items) |*item| {
        switch (item.tab) {
            // The preview has no account for them, and no devices.
            .account, .encryption, .devices, .packs, .notifications, .calls => if (item.control != .toggle) continue,
            else => {},
        }
        if (item.tab == .notifications) continue;
        lookFor(t, settings, item.title.source);
        var buffer: [128]u8 = undefined;
        const label = if (item.control == .page)
            try std.fmt.bufPrint(&buffer, "Settings / {s}", .{item.title.source})
        else
            try std.fmt.bufPrint(&buffer, "{s}, {s}", .{ item.title.source, item.tab.shortLabel() });
        press(t, label) catch |err| {
            std.debug.print("no result: {s}\n", .{item.title.source});
            return err;
        };
        try expectEqual(item.tab, settings.tab);
        p.frame();
        if (item.control == .page) {
            try expect(settings.reveal == null);
            if (item.tab == .shortcuts) try expect(inView(t, "Quick switcher"));
            continue;
        }
        const shown = if (std.mem.eql(u8, item.title.source, "Messages waiting to be sent")) "Messages waiting to be sent (0)" else if (t.hasText(item.title.source)) item.title.source else item.under orelse return error.NotShown;
        if (!inView(t, shown)) {
            std.debug.print("not in view: {s}\n", .{item.title.source});
            return error.NotInView;
        }
    }
}

test "the pages of the settings have no switch that the search does not know" {
    var p: Preview = undefined;
    try p.start(1040, 4000);
    defer p.deinit();
    const t = &p.tester;
    const settings = &p.state.workspace.settings;
    p.shortcut(settings_key);
    for (Settings.all_tabs) |tab| {
        settings.tab = tab;
        p.frame();
        var elements: std.ArrayList(ui.access.Element) = .empty;
        try ui.access.tree(&t.ctx, t.ctx.alloc(), &elements);
        for (elements.items) |element| {
            if (element.role != .switch_toggle or std.mem.eql(u8, element.label, "Include facts about this program")) continue;
            for (&SettingsItems.items) |*item| {
                if (item.tab == tab and std.mem.eql(u8, item.title.source, element.label)) break;
            } else {
                std.debug.print("not in src/ui/SettingsItems.zig: {s}\n", .{element.label});
                return error.NotFound;
            }
        }
    }
}

test "the search of the settings leads to what needs an account" {
    var app: App = undefined;
    try app.start(null, "");
    defer app.deinit();
    const t = &app.tester;
    const settings = &app.state.workspace.settings;
    app.state.workspace.side_panel_open = false;
    settings.is_open = true;
    t.resize(1040, 500);
    // The first ones are asked for before their page has read anything.
    for ([_][2]Text{
        .{ "delete account", "Deactivate account, Account" },
        .{ "rename", "Device name, Devices" },
        .{ "logout", "Sign out of Zatrix, Account" },
        .{ "choose a new password", "Password, Account" },
        .{ "nickname", "Display name, Account" },
        .{ "e-mail", "Email addresses and phone numbers, Account" },
        .{ "encryption keys", "Encryption keys, Connection" },
    }) |case| {
        lookFor(t, settings, case[0]);
        try press(t, case[1]);
        const comma = std.mem.findScalarLast(u8, case[1], ',').?;
        const title = if (std.mem.eql(u8, case[0], "rename")) "Rename" else case[1][0..comma];
        for (0..60) |_| {
            app.frame();
            if (inView(t, title)) break;
            try std.Io.sleep(io, .fromMilliseconds(15), .awake);
        } else {
            std.debug.print("not in view: {s}\n", .{title});
            return error.NotInView;
        }
    }
    // Enter takes the one that is called so, before the page with a longer name.
    try press(t, "Search settings");
    t.typeText("stickers");
    app.frame();
    t.key(.enter);
    app.frame();
    try expect(app.state.workspace.pack_editor.tab == .stickers);
    // It can be left again.
    try press(t, "Emojis (0)");
    app.frame();
    try expect(app.state.workspace.pack_editor.tab == .emojis);
}

test "the search of the settings gives way to a page that is asked for, and leaves nothing behind" {
    var app: App = undefined;
    try app.start(null, "");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.settings.is_open = true;
    app.frame();
    try press(t, "Search settings");
    t.typeText("outbox");
    app.frame();
    _ = t.shortcut(.{ .key = '/', .cmd = true });
    app.frame();
    try expect(ws.settings.tab == .shortcuts and t.hasText("Quick switcher"));

    // What is hidden does not take Escape first.
    ws.settings.tab = .appearance;
    ws.settings.theme_form = .save;
    app.frame();
    try press(t, "Search settings");
    t.typeText("outbox");
    app.frame();
    _ = t.shortcut(escape);
    app.frame();
    try expect(ws.settings.theme_form == .save and ws.settings.query.text().len == 0);

    // A new recovery key shows once, so nothing may cover it.
    try press(t, "Search settings");
    t.typeText("outbox");
    app.frame();
    ws.setup.new_key = try @import("session.zig").zeroing_gpa.dupe(u8, "synthetic");
    app.frame();
    try expect(ws.settings.tab == .encryption and ws.settings.query.text().len == 0);
    t.typeText("outbox");
    app.frame();
    try expect(ws.settings.query.text().len == 0);
    ws.setup.deinit();
    ws.setup = .{};

    // Undo could bring the text back to the next account.
    app.frame();
    try press(t, "Search settings");
    t.typeText("outbox");
    app.frame();
    const wide = ws.settings.query.last_id;
    try expect(t.ctx.edits.contains(wide));
    t.resize(375, 720);
    app.frame();
    const narrow = ws.settings.query.last_id;
    ws.resetSession(io, &t.ctx);
    try expect(!t.ctx.edits.contains(wide) and !t.ctx.edits.contains(narrow));
}

test "each page of the settings is in view beside the search, with room for the taller text of other systems" {
    var p: Preview = undefined;
    try p.start(1040, 700);
    defer p.deinit();
    p.shortcut(settings_key);
    const settings = &p.state.workspace.settings;
    for (Settings.all_tabs) |tab| {
        errdefer std.debug.print("{t}\n", .{tab});
        try p.click(tab.shortLabel());
        try expect(settings.tab == tab);
    }
}

test "the connection is a tab of the settings, from wherever it is asked for" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    const t = &p.tester;
    ws.main_view = .notifications;
    ws.worker.offline = true;
    p.frame();
    const Way = enum { tab, palette, foot };
    for ([_]f32{ 1040, 700 }) |width| for (std.enums.values(Way)) |way| {
        errdefer std.debug.print("{t} at {d}\n", .{ way, width });
        t.resize(width, 720);
        // Each way brings the right tab, whichever was open before.
        ws.settings.tab = .appearance;
        ws.main_view = .timeline;
        ws.show_room = false;
        ws.side_panel_open = false;
        p.frame();
        switch (way) {
            .tab => {
                p.shortcut(settings_key);
                try p.click("Connection");
            },
            .palette => {
                p.shortcut(.{ .key = 'p', .cmd = true, .shift = true });
                try t.clickText("Open connection status");
                p.frame();
            },
            .foot => {
                try t.clickText("Connection details");
                p.frame();
            },
        }
        try expect(ws.settings.is_open and ws.main_view == .timeline);
        for ([_]Text{ "Settings / Connection", "Offline", "Updating conversations", "Messages waiting to be sent (0)", "Reconnect now" }) |text| try expect(t.hasText(text));
        // It is no page of its own any more.
        try expect(!isShown(t, "Back to timeline") and !isShown(t, "Back"));
        p.shortcut(escape);
        try expect(!ws.settings.is_open and ws.main_view == .timeline);
    };
}

test "Tab stays in a dialog, and closing it gives the keyboard back" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const t = &p.tester;
    const dock = find(t, "Settings (Ctrl+,)").?;
    t.ctx.focusId(dock.id);
    p.frame();
    t.key(.enter);
    p.frame();
    try expect(p.state.workspace.settings.is_open);
    for (0..40) |_| {
        t.key(.tab);
        t.settle(0.05);
        const rect = t.ctx.rects.get(t.ctx.focus) orelse return error.NoFocus;
        // The dialog is 24 px from each edge of the window.
        try expect(rect.x >= 24 and rect.x + rect.w <= 1016 and rect.y >= 24);
    }
    p.shortcut(escape);
    try expectEqual(dock.id, t.ctx.focus);
}

test "Escape closes the innermost thing first" {
    var p: Preview = undefined;
    try p.start(1040, 900);
    defer p.deinit();
    const ws = &p.state.workspace;
    ws.main_view = .space_overview;
    p.shortcut(settings_key);
    try p.click("Import theme");
    try expectEqual(.import, ws.settings.theme_form);
    p.shortcut(escape);
    try expect(ws.settings.theme_form == .none and ws.settings.is_open);
    p.shortcut(escape);
    try expect(!ws.settings.is_open and ws.main_view == .space_overview);

    try p.click("Create");
    try p.click("New room");
    try expect(ws.create.is_open and ws.create_menu.at == null);
    p.shortcut(escape);
    try expect(!ws.create.is_open and ws.main_view == .space_overview);
    p.shortcut(escape);
    try expectEqual(.timeline, ws.main_view);
}

test "the + of the rail makes a Space, and the one of the rooms a room" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try press(t, "New Space");
    try expect(ws.create.is_open and ws.create.kind == .space and ws.create_menu.at == null);
    try expect(isShown(t, "Create Space"));
    app.escape();
    try expect(!ws.create.is_open);

    try press(t, "Create or join a room");
    try expect(!ws.create.is_open);
    for ([_]Text{ "New room", "Join a room by address", "Explore public rooms" }) |label| try expect(isShown(t, label));
    for ([_]Text{ "New Space", "Direct message", "Invite people" }) |label| try expect(!isShown(t, label));
}

test "a menu offers what can be started here, by pointer and by keyboard" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    const at_home = [_]Text{ "Direct message", "New room", "New Space", "Join a room by address", "Explore public rooms" };
    const in_space = [_]Text{ "New room in this Space", "Add an existing room" };
    ws.main_view = .home;
    app.frame();
    try press(t, "Create or join");
    for (at_home) |label| try expect(isShown(t, label));
    for (in_space) |label| try expect(!isShown(t, label));
    try expect(!isShown(t, "Invite people"));
    app.escape();
    // The rail has a button of the name "New Space".
    try expect(ws.create_menu.at == null and !isShown(t, "New room"));
    // A click beside it does nothing else.
    try press(t, "Create or join");
    t.click(1100, 1300);
    app.frame();
    try expect(ws.create_menu.at == null and ws.main_view == .home);

    // Down, down, Enter.
    try press(t, "Create or join");
    t.key(.down);
    t.key(.down);
    t.key(.enter);
    app.frame();
    try expect(ws.create.is_open and ws.create.kind == .room and ws.create.space == null);
    app.escape();
    try press(t, "Create or join");
    try press(t, "Direct message");
    try expect(ws.new_message.is_open and t.hasText("New message"));
    t.click(3, 3);
    app.frame();
    try expect(!ws.new_message.is_open);
    try press(t, "Create or join");
    try press(t, "Explore public rooms");
    try expect(ws.main_view == .space_overview and ws.space_id == null);

    try addSpace(&app, "{\"users\":{\"" ++ alice ++ "\":50}}");
    try press(t, "Garden");
    try press(t, "Create or join a room");
    for (in_space) |label| try expect(isShown(t, label));
    try expect(!isShown(t, "Invite people"));
    for (at_home) |label| try expect(!isShown(t, label));
    try press(t, "New room in this Space");
    try expect(t.hasText("New room in Garden"));
    app.escape();
    try press(t, "Create or join a room");
    try press(t, "Add an existing room");
    try expect(t.hasText("Add rooms to Garden") and isShown(t, "Add"));
    app.escape();

    // A narrow window has neither the rail nor the list beside the page, so one menu has it all.
    const size = t.ctx.size;
    t.resize(700, 900);
    app.frame();
    try press(t, "Create or join");
    for (in_space) |label| try expect(isShown(t, label));
    try expect(isShown(t, "Invite people") and isShown(t, "Direct message"));
    for (at_home[1..]) |label| try expect(!isShown(t, label));
    app.escape();
    try press(t, "Back");
    ws.show_room = false;
    app.frame();
    try press(t, "Create or join");
    for (at_home) |label| try expect(isShown(t, label));
    app.escape();
    t.resize(size.w, size.h);
    app.frame();
    try press(t, "Garden");
    try press(t, "Invite people");
    try app.waitText("Name or @user:server");
    try expectEqualStrings(space, ws.invite.room.?);
    app.escape();

    // Nothing that the Space does not allow.
    try app.hub.setState(space, "m.room.power_levels", "", bob, "{\"users\":{}}");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return !x.state.workspace.worker.rooms.spaces[0].can_add;
        }
    }.ready);
    try press(t, "Create or join a room");
    for (in_space) |label| try expect(!isShown(t, label));
    for ([_]Text{ "New room", "Join a room by address", "Explore public rooms" }) |label| try expect(isShown(t, label));
    try expect(!isShown(t, "Direct message") and !isShown(t, "New Space"));
}

test "a Space is created in a dialog that says what is wrong, waits, and then opens it" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    const create = "POST /_matrix/client/v3/createRoom";
    try press(t, "New Space");
    // The first field has the keyboard, and Enter sends the form.
    t.key(.enter);
    app.frame();
    try expect(t.hasText("Enter a name."));
    t.typeText(&@as([256]u8, @splat('x')));
    app.frame();
    try expect(t.hasText("This name is too long."));
    try press(t, "Create Space");
    try expectEqual(0, app.hub.count(create));
    ws.create.name.set("  Guild ");
    ws.create.topic.set("Who we are");
    app.frame();
    try expect(!t.hasText("This name is too long.") and !t.hasText("Enter a name."));
    try expect(!t.hasText("Enable end-to-end encryption") and !isShown(t, "Members of this Space"));

    // While it is on its way a click beside is no way out, and a failure keeps the form.
    {
        // The server does not answer yet.
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        app.hub.fault = .{ .match = create, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
        try press(t, "Create Space");
        try expect(ws.create.running != null and t.hasText("Creating…"));
        t.click(3, 3);
        app.frame();
        try expect(ws.create.is_open);
    }
    try app.waitText("Could not create the Space: not allowed.");
    try expectEqualStrings("  Guild ", ws.create.name.text());

    // One that was closed comes back with the reason.
    app.hub.fault = .{ .match = create, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    try press(t, "Everyone");
    try t.clickText("Create Space");
    ws.create.close(&t.ctx);
    try app.waitText("Could not create the Space: not allowed.");

    try press(t, "Create Space");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return !x.state.workspace.create.is_open;
        }
    }.ready);
    try expectEqual(3, app.hub.count(create));
    try expect(ws.main_view == .space_overview);
    try expect(t.hasText("Rooms in this Space") and t.hasText("Guild"));
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const body = for (app.hub.bodies.items) |body| {
        if (std.mem.find(u8, body, "public_chat") != null) break body;
    } else return error.NoRequest;
    for ([_]Text{ "\"name\":\"Guild\"", "\"topic\":\"Who we are\"", "\"type\":\"m.space\"" }) |part| try expect(std.mem.find(u8, body, part) != null);
    try expect(std.mem.find(u8, body, "m.room.encryption") == null);
}

test "a new Space gets the chosen picture, and stays if that fails" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    const put_avatar = "/state/m.room.avatar";
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var pixels: [16 * 16 * 4]u8 = @splat(120);
    const bytes = try ui.png.encode(std.testing.allocator, .{ .bytes = &pixels, .width = 16, .height = 16 });
    defer std.testing.allocator.free(bytes);
    try dir.dir.writeFile(io, .{ .sub_path = "guild.png", .data = bytes });
    const root = try dir.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "guild.png" });
    defer std.testing.allocator.free(path);

    // An encrypted room takes one too, and says that the picture is not encrypted.
    ws.create.open(&t.ctx, .room, null);
    app.frame();
    try expect(isShown(t, "Choose picture…") and t.containsText("It is never encrypted."));
    ws.create.name.set("Shed");
    ws.create.setPicture(path);
    app.frame();
    try press(t, "Create room");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            for (x.state.workspace.worker.rooms.items) |r| if (std.mem.eql(u8, r.title, "Shed") and r.avatar_url != null) return true;
            return false;
        }
    }.ready);
    try expectEqual(1, app.hub.count(put_avatar));
    // What was chosen can be taken back.
    try press(t, "New Space");
    try expect(isShown(t, "Choose picture…") and !isShown(t, "Remove picture"));
    try expect(t.containsText("It is never encrypted."));
    ws.create.setPicture(path);
    app.frame();
    try expect(t.hasText("guild.png") and isShown(t, "Change picture…"));
    try press(t, "Remove picture");
    try expect(ws.create.picture == null and !t.hasText("guild.png"));
    ws.create.setPicture(path);
    app.escape();
    try expect(ws.create.picture == null);

    for ([_]Text{ "Guild", "Yard" }) |name| {
        const fails = name[0] == 'Y';
        try press(t, "New Space");
        ws.create.name.set(name);
        ws.create.setPicture(path);
        app.frame();
        if (fails) app.hub.fault = .{ .match = put_avatar, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
        try press(t, "Create Space");
        try wait(&app, struct {
            fn ready(x: *App) bool {
                const w = &x.state.workspace;
                return !w.create.is_open and w.create.uploads.count() == 0;
            }
        }.ready);
        try expect(ws.create.picture == null and ws.main_view == .space_overview);
        try expect(t.hasText("Rooms in this Space") and t.hasText(name));
        const failure = "Could not set the new picture: not allowed. Try again in the settings.";
        if (fails) try app.waitText(failure) else {
            try expect(!t.containsText("Could not set the new picture"));
            try wait(&app, struct {
                fn ready(x: *App) bool {
                    for (x.state.workspace.worker.rooms.spaces) |s| if (s.avatar_url != null) return true;
                    return false;
                }
            }.ready);
        }
    }
    try expectEqual(3, app.hub.count(put_avatar));

    // Nothing of it outlives the session.
    try press(t, "New Space");
    ws.create.setPicture(path);
    ws.resetSession(io, &t.ctx);
    try expect(ws.create.picture == null and !ws.create.is_open);
}

test "a closed form does not take the user away once its room is there" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const before = try std.testing.allocator.dupe(u8, ws.selected.?);
    defer std.testing.allocator.free(before);
    try press(&app.tester, "Create or join a room");
    try press(&app.tester, "New room");
    app.tester.typeText("Shed");
    app.frame();
    try app.tester.clickText("Create room");
    ws.create.close(&app.tester.ctx);
    try app.waitText("Shed");
    for (0..5) |_| app.frame();
    try expectEqualStrings(before, ws.selected.?);
    try expect(!ws.create.is_open);
}

test "a new room that its Space did not take says so" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const t = &app.tester;
    try addSpace(&app, "{\"users\":{\"" ++ alice ++ "\":100}}");
    try press(t, "Garden");
    try press(t, "Create or join a room");
    try press(t, "New room in this Space");
    t.typeText("Shed");
    app.frame();
    app.hub.fault = .{ .match = "m.space.child", .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\"}" };
    try press(t, "Create in this Space");
    try app.waitText("Could not add this room to its Space: not allowed. Add it from the menu of the Space.");
    try expect(std.mem.startsWith(u8, app.state.workspace.selected.?, "!created"));
}

test "a message that comes in behind a dialog is read once the dialog is gone" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return x.hub.count("/read_markers") == 1 and !x.state.workspace.worker.hasPendingActions();
        }
    }.ready);
    for ([_]Text{ "news", "more news" }, 1..) |body, read| {
        if (read == 1) ws.settings.is_open = true else ws.manage("!room:matrix.test", .general);
        app.frame();
        var buffer: [64]u8 = undefined;
        try app.hub.receiveMessage("!room:matrix.test", bob, try std.fmt.bufPrint(&buffer, "{{\"msgtype\":\"m.text\",\"body\":\"{s}\"}}", .{body}));
        try app.waitText(body);
        // Longer than the receipt waits for more.
        for (0..150) |_| {
            app.frame();
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        try expectEqual(read, app.hub.count("/read_markers"));
        app.escape();
        for (0..2000) |_| {
            app.frame();
            if (app.hub.count("/read_markers") == read + 1 and !ws.worker.hasPendingActions()) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.Timeout;
    }
}

test "the settings of a room are a dialog in every theme and width, with the card of a member over it" {
    var app: App = undefined;
    try app.start(alice, "{\"users\":{\"" ++ alice ++ "\":100}}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.side_panel_tab = .details;
    app.frame();
    const opener = find(t, "Members and access").?;
    for (0..design.presets.len) |preset| for ([_][2]f32{ .{ 1440, 900 }, .{ 1040, 720 }, .{ 700, 600 }, .{ 375, 560 } }) |size| {
        app.state.gallery.preset = preset;
        t.resize(size[0], size[1]);
        ws.show_room = true;
        ws.manage("!room:matrix.test", .general);
        app.frame();
        try app.waitText("Topic");
        for ([_]Text{ close_label, "Close", "Members and roles", "Banned users" }) |label| {
            const rect = (find(t, label) orelse return error.Missing).rect;
            try expect(rect.x >= 0 and rect.y >= 0 and rect.x + rect.w <= size[0] and rect.y + rect.h <= size[1]);
        }
        try expect(t.hasText("Room settings") and t.hasText("from bob"));
        try expect(!isShown(t, "Side panel") and !isShown(t, if (size[0] < design.space.compact_breakpoint) "Media and files" else "More about this room"));
        // Tab stays inside.
        const margin: f32 = if (size[0] < 780) 8 else 24;
        for (0..30) |_| {
            t.key(.tab);
            t.settle(0.05);
            const rect = t.ctx.rects.get(t.ctx.focus) orelse return error.NoFocus;
            try expect(rect.x >= margin and rect.x + rect.w <= size[0] - margin);
        }

        // Escape and a click beside close the card first.
        for ([_]bool{ true, false }) |by_key| {
            try press(t, "Members and roles");
            try press(t, "Robert");
            try expect(t.hasText("Messages here") and isShown(t, "Copy ID"));
            // The card is all there is.
            try expect(!isShown(t, "Banned users") and !isShown(t, close_label));
            if (by_key) app.escape() else t.click(2, size[1] / 2);
            app.frame();
            try expect(!t.hasText("Messages here") and ws.managed_id != null and isShown(t, "Banned users") and isShown(t, "Close"));
        }
        if (preset == 0) app.escape() else if (preset == 1) try press(t, close_label) else t.click(2, size[1] / 2);
        app.frame();
        try expect(ws.managed_id == null and ws.main_view == .timeline and t.hasText("from bob"));
    };
    t.resize(1160, 1400);
    app.frame();
    // Whoever opened it with the keyboard is back there.
    t.ctx.focusId(opener.id);
    app.frame();
    t.key(.enter);
    app.frame();
    try expect(ws.managed_id != null);
    app.escape();
    try expectEqual(opener.id, t.ctx.focus);
}

test "Message on a card over the room settings leads to the chat" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.manage("!room:matrix.test", .members);
    app.frame();
    try press(t, "Robert");
    try press(t, "Message");
    app.frame();
    try expect(ws.managed_id == null and ws.moderation.member == null and !t.hasText("Room settings"));
    // With encryption the chat starts at once, and the server can have answered already.
    try expect(ws.new_message.is_open or ws.new_message.starting != null or app.hub.count("/createRoom") == 1);
}

test "a room is joined by its address" {
    var app: App = undefined;
    try app.start(alice, "{}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.main_view = .space_overview;
    app.frame();
    try press(t, "Join a room");
    t.typeText("lobby");
    t.key(.enter);
    app.frame();
    try expect(t.hasText("Enter an address like #room:example.org, or a room ID like !abc:example.org."));
    try expectEqual(0, app.hub.count("/join/"));
    ws.create.address.set("!lobby:matrix.test");
    app.frame();
    try press(t, "Join room");
    try app.waitText("Could not join the room: not found.");
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.invites.append(app.hub.arena.allocator(), .{ .room = "!lobby:matrix.test", .sender = bob, .user = alice });
    }
    try press(t, "Join room");
    try wait(&app, struct {
        fn ready(x: *App) bool {
            return !x.state.workspace.create.is_open;
        }
    }.ready);
    try expectEqual(.timeline, ws.main_view);
    try expectEqualStrings("!lobby:matrix.test", ws.selected.?);
}

test "a joined room opens with a click anywhere on its row, or with Enter" {
    var p: Preview = undefined;
    try p.start(1240, 900);
    defer p.deinit();
    const ws = &p.state.workspace;
    const t = &p.tester;
    for (0..design.presets.len) |preset| for ([_]f32{ 1240, 1040, 700, 375 }) |width| {
        p.state.gallery.preset = preset;
        t.resize(width, 900);
        const Way = enum { name, edge, keyboard };
        for (std.enums.values(Way)) |way| {
            try openSpace(ws, "core");
            p.frame();
            try expect(!t.hasText("Open") and !t.hasText("Browse"));
            // Only what is not joined has a button.
            try expect(t.hasText("Request to join") and t.hasText("Community"));
            const row = find(t, "Open Engineering, Encrypted").?;
            try expect(row.rect.x + row.rect.w <= width);
            switch (way) {
                .name => t.click(row.rect.x + 30, row.rect.y + 12),
                .edge => t.click(row.rect.x - 6, row.rect.y + row.rect.h / 2),
                .keyboard => {
                    t.ctx.focusId(row.id);
                    p.frame();
                    t.key(.enter);
                },
            }
            p.frame();
            try expectEqual(.timeline, ws.main_view);
            try expectEqualStrings("dev", ws.selected.?);
        }
    };
}

test "a dialog is legible in a small window, and its content scrolls" {
    var p: Preview = undefined;
    try p.start(375, 320);
    defer p.deinit();
    const t = &p.tester;
    p.state.workspace.create.open(&t.ctx, .room, "core");
    p.frame();
    // The sample Space is not the user's to change, so its form does not even open.
    try expect(!p.state.workspace.create.is_open);
    p.state.workspace.create.open(&t.ctx, .room, null);
    p.frame();
    for ([_]Text{ "Cancel", "Create room", close_label }) |label| {
        const rect = find(t, label).?.rect;
        try expect(rect.x >= 0 and rect.x + rect.w <= 375 and rect.y + rect.h <= 320);
    }
    const note = "This is a preview. Sign in to create and join rooms.";
    // Over the buttons, which stay where they are.
    const bottom = 320 - 8 - 56;
    const below = t.findText(note).?;
    try expect(below.y + below.h > bottom);
    t.scroll(180, 150, -400);
    p.frame();
    const after = t.findText(note).?;
    try expect(after.y + after.h <= bottom);
    // There is no server to ask.
    try expect(!find(t, "Create room").?.enabled);
}
