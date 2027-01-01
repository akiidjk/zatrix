//! Languages, native behavior and accessibility over all main screens and dialogs, headless.
const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const design = @import("design.zig");
const i18n = @import("i18n.zig");
const spellcheck = @import("spellcheck.zig");
const shortcuts = @import("shortcuts.zig");
const Preferences = @import("Preferences.zig");
const Settings = @import("ui/Settings.zig");
const Workspace = @import("Workspace.zig");
const App = @import("moderation_test.zig").App;
const contracts = @import("calls/RtcContracts.zig");
const rtc_rooms_test = @import("rtc_rooms_test.zig");
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const room = "!room:matrix.test";
const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const call_room = "!call:matrix.test";

const escape: ui.Shortcut = .{ .key = ui.Shortcut.escape };
const settings_key: ui.Shortcut = .{ .key = ',', .cmd = true };
const palette_key: ui.Shortcut = .{ .key = 'p', .cmd = true, .shift = true };
const switcher_key: ui.Shortcut = .{ .key = 'k', .cmd = true };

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

    fn shortcut(self: *Preview, s: ui.Shortcut) void {
        _ = self.tester.shortcut(s);
        self.frame();
    }
};

fn elements(t: *ui.Tester) ![]const ui.access.Element {
    var out: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, t.ctx.alloc(), &out);
    return out.items;
}

fn find(t: *ui.Tester, label: Text) !ui.access.Element {
    for (try elements(t)) |element| if (std.mem.eql(u8, element.label, label)) return element;
    std.debug.print("missing: {s}\n", .{label});
    return error.Missing;
}

/// Clicks it, and scrolls the dialog in the middle of the window to it before.
fn press(t: *ui.Tester, label: Text) !void {
    for (0..60) |turn| {
        for (try elements(t)) |element| {
            if (std.mem.eql(u8, element.label, label)) break;
        } else {
            t.scroll(t.ctx.size.w / 2, t.ctx.size.h / 2, if (turn < 20) -120 else 120);
            t.settle(0.1);
            continue;
        }
        break;
    }
    const rect = (try find(t, label)).rect;
    t.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    t.settle(0.2);
}

/// What is wrong on the screen for someone who does not see it, uses only the keyboard, or reads Italian.
pub fn audit(t: *ui.Tester, name: Text, locale: i18n.Locale) !usize {
    const c = &t.ctx;
    var found: usize = 0;
    for (try elements(t)) |element| {
        const is_control = switch (element.role) {
            .static_text, .group, .list, .row, .image, .popover, .listbox, .progress_indicator => false,
            else => true,
        };
        if (is_control and std.mem.trim(u8, element.label, " ").len == 0) {
            std.debug.print("{s}: a {t} without a label at {any}\n", .{ name, element.role, element.rect });
            found += 1;
        }
        // The keyboard has the buttons beside the slider of the text size.
        const is_text_size = element.role == .slider and std.mem.eql(u8, element.label, locale.t("Text size"));
        if (is_control and element.enabled and !is_text_size and element.role != .splitter and element.role != .option and !isFocusable(c, element.id)) {
            std.debug.print("{s}: not reached with Tab: {t} {s}\n", .{ name, element.role, element.label });
            found += 1;
        }
        // All of it, and not only what is in view. The button that waits for the keyboard is a point.
        const h = if (c.rects.get(element.id)) |rect| rect.h else 0;
        if ((element.role == .button or element.role == .tab or element.role == .switch_toggle) and h > 1 and h < design.space.target_min - 0.5) {
            std.debug.print("{s}: only {d} high: {s}\n", .{ name, h, element.label });
            found += 1;
        }
        if (isLeftInEnglish(locale, element.label)) {
            std.debug.print("{s}: English label: {s}\n", .{ name, element.label });
            found += 1;
        }
    }
    for (c.nodes.items, 0..) |node, i| {
        if (isCutOff(c, @intCast(i))) {
            std.debug.print("{s}: cut off: {s}\n", .{ name, ui.access.textOf(c, c.alloc(), @intCast(i)) catch "" });
            found += 1;
        }
        if (node.content != .text) continue;
        const text = node.content.text.str;
        if (isLeftInEnglish(locale, text)) {
            std.debug.print("{s}: English text: {s}\n", .{ name, text });
            found += 1;
        }
    }
    for (c.last_focusable_ids.items) |id| for (try elements(t)) |element| {
        if (element.id == id) break;
    } else {
        // Scrolled out of view, where Tab brings it back.
        const rect = c.rects.get(id) orelse continue;
        if (isCovered(c, id, rect)) continue;
        const label = for (c.a11y_items.items) |item| {
            if (item.id == id) break item.label;
        } else "nothing";
        std.debug.print("{s}: Tab stops at what screen readers miss: {s} {any}\n", .{ name, label, rect });
        found += 1;
    };
    return found;
}

/// Whether a text or a control goes over the side of the box that clips it, and cannot be scrolled to.
fn isCutOff(c: *ui.Context, index: u32) bool {
    const node = c.node(index);
    if (node.content != .text and !node.interactive or node.rect.w == 0) return false;
    // A ZWJ emoji sequence that the platform font only has in parts is wider than its button.
    if (node.content == .text and std.mem.find(u8, node.content.text.str, "\u{200d}") != null) return false;
    var at = index;
    while (at != 0) {
        at = c.node(at).parent;
        const box = c.node(at);
        if (box.style.scroll_x) return false;
        // A field shows the part with the caret.
        if (box.text_input) return false;
        if (at != 0 and !box.style.clip and !box.style.scroll and !box.interactive) continue;
        return node.rect.x < box.rect.x - 1 or node.rect.x + node.rect.w > box.rect.x + box.rect.w + 1;
    }
    return false;
}

/// Whether nothing of it shows.
fn isCovered(c: *ui.Context, id: u64, rect: ui.Rect) bool {
    var index: u32 = for (c.nodes.items, 0..) |node, i| {
        if (node.id == id) break @intCast(i);
    } else return true;
    var left = @max(rect.x, 0);
    var top = @max(rect.y, 0);
    var right = @min(rect.x + rect.w, c.size.w);
    var bottom = @min(rect.y + rect.h, c.size.h);
    while (index != 0) {
        index = c.node(index).parent;
        const box = c.node(index);
        if (!box.style.scroll and !box.style.scroll_x and !box.style.clip) continue;
        left = @max(left, box.rect.x);
        top = @max(top, box.rect.y);
        right = @min(right, box.rect.x + box.rect.w);
        bottom = @min(bottom, box.rect.y + box.rect.h);
    }
    return right <= left or bottom <= top;
}

fn isFocusable(c: *ui.Context, id: u64) bool {
    return std.mem.findScalar(u64, c.last_focusable_ids.items, id) != null;
}

fn isLeftInEnglish(locale: i18n.Locale, text: Text) bool {
    if (locale == .en) return false;
    // Themes keep their names. "Cobalt" is a color too.
    for (design.presets) |preset| if (std.mem.eql(u8, preset.name, text)) return false;
    for (i18n.all) |entry| if (std.mem.eql(u8, entry.source, text)) {
        if (std.mem.eql(u8, entry.italian, text)) return false;
        // Another text can be translated to it.
        for (i18n.all) |other| if (std.mem.eql(u8, other.italian, text)) return false;
        return true;
    };
    return false;
}

const Screen = enum {
    timeline,
    direct,
    home,
    notifications,
    space_overview,
    media_files,
    search,
    side_details,
    side_members,
    side_files,
    side_threads,
    side_pinned,
    command_palette,
    quick_switcher,
    find,
    message_menu,
    spelling,
    threads,
    emoji_picker,
    custom_emoji,
    stickers,
    room_menu,
    leave,
    create_menu,
    create_room,
    create_call,
    create_space,
    join,
    new_message,
    new_section,
    rename_section,
    delete_section,
    list_menu,
    empty_list_menu,
    section_menu,
    person_menu,
    text_menu,
    compact_list,
    space_invite,
    poll,
    location,
    live_location,
    export_chat,
    report,
    sign_out,
    add_email,
    add_phone,
    link_device,
    link_code,
    manage_general,
    manage_advanced,
    manage_members,
    manage_permissions,
    manage_requests,
    manage_banned,
    manage_packs,
    manage_pack_edit,
    manage_pack_removal,
    manage_pack_new,
    invite,
    header_menu,
    composer_menu,
    profile_card,
    member_card,
    call_room,
    call_messages,

    fn needsServer(self: Screen) bool {
        return switch (self) {
            .manage_general, .manage_advanced, .manage_members, .manage_permissions, .manage_requests, .manage_banned, .manage_packs, .manage_pack_edit, .manage_pack_removal, .manage_pack_new, .invite, .composer_menu, .member_card, .message_menu, .spelling, .emoji_picker, .custom_emoji, .stickers, .room_menu, .leave, .new_section, .rename_section, .delete_section, .poll, .location, .live_location, .export_chat, .report, .threads, .new_message, .sign_out, .add_email, .add_phone, .link_device, .link_code, .call_room, .call_messages, .section_menu, .person_menu, .text_menu => true,
            else => false,
        };
    }

    fn show(self: Screen, ws: *Workspace, t: *ui.Tester) void {
        const c = &t.ctx;
        const id = ws.selected.?;
        ws.show_room = true;
        switch (self) {
            .timeline => {},
            .direct => ws.room_filter = .direct,
            .home => ws.main_view = .home,
            .notifications => ws.main_view = .notifications,
            .space_overview => ws.main_view = .space_overview,
            .media_files => ws.main_view = .media_files,
            .search => ws.main_view = .search,
            .side_details, .side_members, .side_files, .side_threads, .side_pinned => {
                if (c.size.w < design.space.compact_breakpoint) ws.side_page = true else ws.side_panel_open = true;
                ws.side_panel_tab = switch (self) {
                    .side_details => .details,
                    .side_members => .members,
                    .side_files => .files,
                    .side_threads => .threads,
                    else => .pinned,
                };
            },
            .command_palette => _ = t.shortcut(palette_key),
            .quick_switcher => _ = t.shortcut(switcher_key),
            .find => ws.find.open(),
            .message_menu => for (c.a11y_items.items) |item| {
                if (!std.mem.eql(u8, item.label, "Message actions") and !std.mem.eql(u8, item.label, "Azioni del messaggio")) continue;
                const rect = c.rects.get(item.id) orelse continue;
                t.secondaryClick(rect.x - 40, rect.y + 6);
                break;
            },
            .spelling => {
                const draft = &ws.drafts.getPtr(id).?.buffer;
                // Escape closed it on the way here.
                draft.set("");
                draft.focus();
                c.changed = true;
                t.settle(0.2);
                draft.set("teh end");
                draft.want_selection = .{ 1, 1 };
                draft.focus();
                c.changed = true;
                t.settle(0.2);
            },
            .emoji_picker, .custom_emoji, .stickers => {
                ws.message_actions.picker_for = .room;
                ws.message_actions.picker.open(c);
                ws.message_actions.picker.tab = if (self == .stickers) .stickers else if (self == .custom_emoji) .custom else .emoji;
            },
            .threads => ws.setActiveThreadRoot("$event0"),
            .room_menu => ws.room_menu.open(c, id),
            .leave => ws.room_menu.askLeave(c, id, null),
            .create_menu => ws.create_menu.open(c, .all),
            .create_room => ws.create.open(c, .room, null),
            .create_call => ws.create.open(c, .call, null),
            .create_space => ws.create.open(c, .space, null),
            .join => ws.create.open(c, .join, null),
            .new_message => ws.new_message.open(c, ""),
            .new_section => ws.sections.open(c, id),
            .rename_section => ws.sections.openRename(c, "u.Orchard", &.{}),
            .delete_section => ws.sections.openDelete(c, "u.Orchard"),
            .list_menu => ws.list_menu.open(c, "\x00"),
            .empty_list_menu => ws.list_menu.openAt(c, "\x01", .{ .x = 120, .y = 300 }),
            .section_menu => {
                _ = ws.settings.sections.create("u.Orchard");
                ws.list_menu.openAt(c, "u.Orchard", .{ .x = 120, .y = 300 });
            },
            .person_menu => ws.moderation.person_menu.open(c, bob, .{ .x = 200, .y = 300 }),
            .text_menu => {
                const draft = &ws.drafts.getPtr(id).?.buffer;
                draft.set("text");
                draft.focus();
                c.changed = true;
                t.settle(0.2);
                const rect = c.rects.get(draft.last_id).?;
                t.secondaryClick(rect.x + 10, rect.y + 10);
            },
            .compact_list => {
                ws.settings.compact_sidebar = true;
                ws.show_room = false;
            },
            .space_invite => {
                // A sync that brings none takes it away.
                ws.worker.rooms.invites = &.{.{ .room_id = "!orchard:matrix.test", .title = "Orchard", .inviter = bob, .inviter_name = "Bob", .is_space = true, .is_public = false, .member_count = 3, .topic = "Trees" }};
                ws.showInvite("!orchard:matrix.test");
            },
            .poll => ws.polls.create(c, id),
            .location => ws.locations.create(c, id, "95"),
            .live_location => {
                ws.locations.create(c, id, "");
                ws.locations.what = 2;
            },
            .export_chat => ws.export_chat.open(io, c, id, true),
            .report => ws.report.openUser(c, bob),
            .sign_out => ws.askSignOut(c, .account),
            .add_email => ws.account_security.open(.email),
            .add_phone => ws.account_security.open(.phone),
            .link_device, .link_code => {
                ws.link_device.is_open = true;
                ws.link_device.login.is_entering = self == .link_code;
            },
            .manage_general => ws.manage(id, .general),
            .manage_advanced => ws.manage(id, .advanced),
            .manage_members => ws.manage(id, .members),
            .manage_permissions => ws.manage(id, .permissions),
            .manage_requests => ws.manage(id, .requests),
            .invite => ws.invite.open(c, id),
            .header_menu => ws.more_menu.open(c, "hdr-more"),
            .composer_menu => ws.more_menu.open(c, "cmp-more"),
            .profile_card => {
                // A narrow window has the button below the room list.
                if (c.size.w < design.space.compact_breakpoint) ws.show_room = false;
                ws.profile_card.open(c);
            },
            .manage_banned => ws.manage(id, .banned),
            .manage_packs, .manage_pack_edit, .manage_pack_removal, .manage_pack_new => {
                ws.manage(id, .packs);
                // Who may change them is read first.
                for (0..400) |_| {
                    c.changed = true;
                    t.settle(0.1);
                    if (ws.moderation.state() != null and (t.hasText("New pack…") or t.hasText("Nuovo pacchetto…"))) break;
                    std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
                }
                const names: []const Text = switch (self) {
                    .manage_pack_edit => &.{ "Change sprout", "Modifica sprout" },
                    .manage_pack_removal => &.{ "Remove sprout", "Rimuovi sprout" },
                    .manage_pack_new => &.{ "New pack…", "Nuovo pacchetto…" },
                    else => &.{},
                };
                const target_id: ?u64 = found: {
                    for (names) |name| for (c.a11y_items.items) |item| {
                        if (item.enabled and std.mem.eql(u8, item.label, name)) break :found item.id;
                    };
                    break :found null;
                };
                if (target_id) |button_id| {
                    // A low window may have to scroll there, so the visible accessibility tree can clip it.
                    c.focus = button_id;
                    t.key(.enter);
                }
            },
            .member_card => ws.moderation.open(c, bob),
            .call_room, .call_messages => {
                ws.pending_select = std.heap.c_allocator.dupe(u8, call_room) catch null;
                c.changed = true;
                t.settle(0.2);
                ws.show_messages = self == .call_messages;
            },
        }
        c.changed = true;
        t.settle(0.2);
    }

    fn away(ws: *Workspace, t: *ui.Tester, home: Text) void {
        // Its buttons over a message would show.
        t.moveTo(-10, -10);
        for (0..4) |_| {
            _ = t.shortcut(escape);
            t.ctx.changed = true;
            t.settle(0.1);
        }
        ws.main_view = .timeline;
        ws.show_room = true;
        ws.room_filter = .all;
        ws.pending_select = std.heap.c_allocator.dupe(u8, home) catch null;
        ws.side_panel_open = false;
        ws.side_page = false;
        ws.settings.compact_sidebar = false;
        t.ctx.changed = true;
        t.settle(0.2);
    }
};

test "every control of the preview has a name, a stop for Tab, a place in the window and Italian" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    var found: usize = 0;
    for (std.enums.values(i18n.Locale)) |locale| {
        ws.settings.language = if (locale == .en) .en else .it;
        for ([_][2]f32{ .{ 1440, 900 }, .{ 1040, 720 }, .{ 800, 640 }, .{ 700, 600 }, .{ 375, 640 } }) |size| {
            p.tester.resize(size[0], size[1]);
            p.frame();
            for (std.enums.values(Screen)) |screen| {
                if (screen.needsServer()) continue;
                screen.show(ws, &p.tester);
                var name: [64]u8 = undefined;
                found += try audit(&p.tester, try std.fmt.bufPrint(&name, "{t} {t} {d}", .{ screen, locale, size[0] }), locale);
                Screen.away(ws, &p.tester, "design");
            }
            for (std.enums.values(Settings.Tab)) |tab| {
                ws.settings.picks_accent = true;
                ws.settings.tab = tab;
                p.shortcut(settings_key);
                var name: [64]u8 = undefined;
                found += try audit(&p.tester, try std.fmt.bufPrint(&name, "settings {t} {t} {d}", .{ tab, locale, size[0] }), locale);
                Screen.away(ws, &p.tester, "design");
            }
            p.shortcut(settings_key);
            ws.settings.query.set("s");
            p.frame();
            found += try audit(&p.tester, "results in the settings", locale);
            Screen.away(ws, &p.tester, "design");
        }
    }
    try expectEqual(0, found);
}

test "every control of a room, its settings and the dialogs over it has a name, a stop for Tab and Italian" {
    var engine: contracts.FakeSfuEngine = .{ .allocator = std.testing.allocator };
    defer engine.deinit();
    var dictionary: spellcheck.Fake = .{ .wrong = &.{.{ .word = "teh", .guesses = &.{ "the", "ten", "tea", "tech", "teth" } }} };
    defer dictionary.release();
    var app: App = undefined;
    try app.start(alice, "{\"users\":{\"" ++ alice ++ "\":100}}");
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.calls.opener = .{ .ctx = &engine, .open = contracts.FakeSfuEngine.open };
    ws.spelling.opener = dictionary.opener();
    try rtc_rooms_test.addRoom(&app, call_room, false, "{\"room_version\":\"11\",\"type\":\"org.matrix.msc3401.call\"}", "{\"name\":\"Planning\"}");
    try app.waitText("Planning");
    try app.hub.setState(room, "im.ponies.room_emotes", "", alice, "{\"images\":{\"sprout\":{\"url\":\"mxc://matrix.test/a\"}}}");
    ws.manage(room, .packs);
    try app.waitText(":sprout:");
    Screen.away(ws, t, room);
    var found: usize = 0;
    for (std.enums.values(i18n.Locale)) |locale| {
        ws.settings.language = if (locale == .en) .en else .it;
        for ([_][2]f32{ .{ 1440, 900 }, .{ 700, 600 }, .{ 375, 640 } }) |size| {
            t.resize(size[0], size[1]);
            app.frame();
            for (std.enums.values(Screen)) |screen| {
                screen.show(ws, t);
                if (screen == .call_room) try expect(ws.rtc.?.session.isIn(call_room));
                if (screen == .spelling) try expect(ws.spelling.is_shown);
                if (screen == .manage_pack_edit) try expect(ws.pack_editor.form == .picture);
                if (screen == .manage_pack_removal) try expect(ws.pack_editor.form == .removal);
                if (screen == .manage_pack_new) try expect(ws.pack_editor.form == .new);
                var name: [64]u8 = undefined;
                found += try audit(t, try std.fmt.bufPrint(&name, "{t} {t} {d}", .{ screen, locale, size[0] }), locale);
                Screen.away(ws, t, room);
            }
            for (std.enums.values(Settings.Tab)) |tab| {
                ws.settings.tab = tab;
                _ = t.shortcut(settings_key);
                app.frame();
                var name: [64]u8 = undefined;
                found += try audit(t, try std.fmt.bufPrint(&name, "settings {t} {t} {d}", .{ tab, locale, size[0] }), locale);
                Screen.away(ws, t, room);
            }
        }
    }
    try expectEqual(0, found);
}

test "the sign-in form has names, stops for Tab and Italian too" {
    var state: desktop.State = .{ .io = io };
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, state.uiView(), .{ .width = 1040, .height = 720 });
    defer t.deinit();
    try desktop.settleRequest(&state, &t);
    var found: usize = 0;
    for ([_]bool{ false, true }) |registering| for ([_]f32{ 1040, 375 }) |width| for (std.enums.values(i18n.Locale)) |locale| {
        state.registering = registering;
        state.system_locale = locale;
        t.resize(width, 720);
        t.ctx.changed = true;
        t.settle(0.2);
        try expect(t.hasText(if (registering) locale.t("Create a Matrix account") else locale.t("Sign in to Matrix")));
        found += try audit(&t, "sign-in", locale);
    };
    // With a QR code, by showing one and by entering that of the other device.
    state.registering = false;
    state.is_qr = true;
    for ([_]bool{ false, true }) |is_entering| for ([_]f32{ 1040, 375 }) |width| for (std.enums.values(i18n.Locale)) |locale| {
        state.qr.is_entering = is_entering;
        state.system_locale = locale;
        t.resize(width, 720);
        t.ctx.changed = true;
        t.settle(0.2);
        try expect(t.hasText(locale.t("Sign in with a QR code")));
        found += try audit(&t, "sign-in with a QR code", locale);
    };
    try expectEqual(0, found);
}

test "every text has an Italian one, which formats the same" {
    try expect(i18n.all.len > 900);
    for (i18n.all) |entry| {
        try expect(entry.italian.len > 0);
        // The compiler checks the arguments. This is for a brace that was lost.
        try expectEqual(std.mem.countScalar(u8, entry.source, '{'), std.mem.countScalar(u8, entry.italian, '{'));
        try expectEqual(std.mem.endsWith(u8, entry.source, "…"), std.mem.endsWith(u8, entry.italian, "…"));
    }
    try expectEqualStrings("Impostazioni", i18n.Locale.it.t("Settings"));
    try expectEqualStrings("Settings", i18n.Locale.en.t("Settings"));
    try expectEqualStrings("Impostazioni", i18n.Locale.it.tr("Settings"));
    try expectEqualStrings("what a server said", i18n.Locale.it.tr("what a server said"));
}

test "the language comes from the locale of the system, and is English for any other and for nonsense" {
    const long: [4096]u8 = @splat('i');
    const cases = [_]struct { Text, ?i18n.Locale }{
        .{ "it_IT.UTF-8", .it }, .{ "it-CH", .it },  .{ "it", .it },     .{ "IT_it", .it },    .{ "it@euro", .it },
        .{ "en_US", .en },       .{ "en", .en },     .{ "C", null },     .{ "C.UTF-8", null }, .{ "POSIX", null },
        .{ "", null },           .{ "de_DE", null }, .{ "ita", null },   .{ "italian", null }, .{ "_IT", null },
        .{ "it\x00", null },     .{ "{s}", null },   .{ "../it", null }, .{ &long, null },     .{ "\xff\xfe", null },
    };
    for (cases) |case| try expectEqual(case[1], i18n.parseLocaleTag(case[0]));

    var vars: std.process.Environ.Map = .init(std.testing.allocator);
    defer vars.deinit();
    try expectEqual(.en, i18n.fromVariables(&vars));
    try vars.put("LANG", "it_IT.UTF-8");
    try expectEqual(.it, i18n.fromVariables(&vars));
    try vars.put("LC_ALL", "");
    try expectEqual(.it, i18n.fromVariables(&vars));
    try vars.put("LC_MESSAGES", "de_DE.UTF-8");
    try expectEqual(.en, i18n.fromVariables(&vars));
    try vars.put("LC_ALL", "it_CH");
    try expectEqual(.it, i18n.fromVariables(&vars));

    try expectEqual(.it, i18n.Choice.system.resolve(.it));
    try expectEqual(.en, i18n.Choice.en.resolve(.it));
    try expectEqual(.it, i18n.Choice.it.resolve(.en));
}

test "a click in the settings changes the language of all that shows, and back" {
    var p: Preview = undefined;
    try p.start(1040, 1200);
    defer p.deinit();
    const t = &p.tester;
    try expect(t.hasText("Rooms"));
    p.shortcut(settings_key);
    try press(t, "Italiano");
    p.frame();
    try expectEqual(.it, p.state.workspace.settings.language);
    try expect(t.hasText("Impostazioni / Aspetto"));
    // The page behind it too.
    try expect(t.hasText("Stanze") and !t.hasText("Rooms"));
    p.shortcut(escape);
    _ = try find(t, "Impostazioni (Ctrl+,)");
    p.shortcut(palette_key);
    try expect(t.hasText("Apri le impostazioni"));
    p.shortcut(escape);
    p.shortcut(settings_key);
    try press(t, "English");
    p.frame();
    try expect(t.hasText("Settings / Appearance") and t.hasText("Rooms"));
    // Nothing of the system is asked in a preview.
    try press(t, "System");
    p.frame();
    try expect(t.hasText("Settings / Appearance"));
    p.state.system_locale = .it;
    p.frame();
    try expect(t.hasText("Impostazioni / Aspetto"));
}

test "language and following the system last until the next start, also under --paper" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    {
        var p: Preview = undefined;
        try p.start(1040, 1200);
        defer p.deinit();
        p.state.data_root = root;
        _ = p.state.preferences.load(io, root);
        p.shortcut(settings_key);
        try press(&p.tester, "Italiano");
        try press(&p.tester, "Segui il sistema");
        for (0..4) |_| p.frame();
    }
    var again: Preferences = .{};
    const kept = again.load(io, root);
    try expectEqual(.it, kept.app.language);
    try expect(kept.look.follow_system_theme);

    // As `main` starts with `--paper`.
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    p.state.data_root = root;
    const choices = p.state.preferences.load(io, root);
    p.state.workspace.customization = choices.look;
    p.state.workspace.settings.choose(choices.app);
    p.state.forced_theme = 1;
    p.state.gallery.preset = 1;
    p.state.workspace.customization.follow_system_theme = false;
    for (0..4) |_| p.frame();
    p.state.workspace.settings.show_typing = !p.state.workspace.settings.show_typing;
    for (0..4) |_| p.frame();
    var last: Preferences = .{};
    try expect(last.load(io, root).look.follow_system_theme);
    try expectEqual(p.state.workspace.settings.show_typing, last.stored.app.show_typing);
}

test "shortcuts are written as on each system" {
    try expectEqualStrings("Cmd", shortcuts.modKey(.macos));
    try expectEqualStrings("Ctrl", shortcuts.modKey(.linux));
    try expectEqualStrings("Ctrl", shortcuts.modKey(.windows));
    try expectEqualStrings("Cmd+Shift+P", shortcuts.label(.macos, "Shift+P"));
    var p: Preview = undefined;
    try p.start(1040, 1200);
    defer p.deinit();
    for ([_]shortcuts.Os{ .macos, .windows, .linux }) |os| {
        p.state.os = os;
        const mod = shortcuts.modKey(os);
        const c = &p.tester.ctx;
        p.frame();
        _ = try find(&p.tester, c.print("Settings ({s}+,)", .{mod}));
        p.state.workspace.settings.tab = .shortcuts;
        p.shortcut(settings_key);
        try expect(p.tester.hasText(c.print("{s}+Shift+P", .{mod})));
        // None is left that belongs to the other system.
        try expect(!p.tester.containsText(if (os == .macos) "Ctrl+" else "Cmd+"));
        p.shortcut(escape);
        p.shortcut(palette_key);
        try expect(p.tester.hasText(c.print("{s}+,", .{mod})));
        p.shortcut(escape);
    }
}

test "the theme follows the system once asked to, until the user picks one" {
    const System = struct {
        var is_dark = true;
        fn isDark() bool {
            return is_dark;
        }
    };
    var p: Preview = undefined;
    try p.start(1040, 1200);
    defer p.deinit();
    p.state.is_dark = System.isDark;
    System.is_dark = false;
    p.frame();
    // Not unless asked.
    try expectEqual(0, p.state.gallery.preset);
    p.shortcut(settings_key);
    try press(&p.tester, "Follow the system");
    p.frame();
    try expectEqual(1, p.state.gallery.preset);
    try expect(!p.tester.ctx.theme.dark);
    // NanoUI draws a frame when the system changes, for a view that chose no theme itself.
    try expect(p.tester.ctx.theme_chosen == null);
    System.is_dark = true;
    p.frame();
    try expectEqual(0, p.state.gallery.preset);
    try expect(p.tester.ctx.theme.dark);
    try press(&p.tester, "Paper");
    p.frame();
    try expectEqual(1, p.state.gallery.preset);
    try expect(!p.state.workspace.customization.follow_system_theme and p.tester.ctx.theme_chosen != null);
}

test "the menu bar opens the settings, and closes nothing else" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    p.state.wants_settings = true;
    p.frame();
    try expect(ws.settings.is_open);
    p.state.wants_settings = true;
    p.frame();
    try expect(!ws.settings.is_open);
    ws.create.open(&p.tester.ctx, .room, null);
    p.frame();
    p.state.wants_settings = true;
    p.frame();
    try expect(ws.create.is_open and !ws.settings.is_open);
}

fn legible(sys: design.System, name: Text) !void {
    const contrast = @import("Palette.zig").contrast;
    const tk = sys.tokens;
    const theme = sys.theme;
    const strong = sys.high_contrast;
    var failed = false;
    for ([_]ui.Color{ theme.background, tk.surface_lowest, tk.surface_low, tk.surface, tk.surface_high }) |under| {
        const Case = struct { Text, ui.Color, f32 };
        for ([_]Case{
            .{ "text", theme.text, if (strong) 7 else 4.5 },
            .{ "muted", tk.on_surface_variant, if (strong) 7 else 4.5 },
            .{ "secondary", tk.secondary, if (strong) 7 else 4.5 },
            .{ "success", tk.success, if (strong) 7 else 4.5 },
            .{ "warning", tk.warning, if (strong) 7 else 4.5 },
            .{ "error", tk.@"error", if (strong) 7 else 4.5 },
            .{ "info", tk.info, if (strong) 7 else 4.5 },
            .{ "mention", tk.mention, if (strong) 7 else 4.5 },
            .{ "lock", tk.lock, if (strong) 7 else 3 },
            // The ring around what has the keyboard, and the edge of the chosen one.
            .{ "accent", theme.accent, 3 },
            .{ "outline", tk.outline, if (strong) 4.5 else 1 },
            // A line that only divides needs no contrast, unless it was asked for.
            .{ "border", tk.outline_variant, if (strong) 3 else 1 },
        }) |case| if (contrast(case[1], under) < case[2]) {
            std.debug.print("{s}: {s} has {d:.2}, not {d}\n", .{ name, case[0], contrast(case[1], under), case[2] });
            failed = true;
        };
    }
    for ([_]struct { Text, ui.Color, ui.Color }{
        .{ "button", theme.accent_text, theme.accent },
        .{ "danger", tk.on_error, tk.error_fill },
        .{ "danger button", theme.danger_text.?, theme.danger },
        .{ "badge", tk.on_mention, tk.mention },
        .{ "success", tk.on_success, tk.success },
        .{ "warning", tk.on_warning, tk.warning },
        .{ "info", tk.on_info, tk.info },
        .{ "tint", tk.on_primary_tint, tk.primary_tint },
        .{ "primary note", tk.on_primary_container, tk.primary_container },
        .{ "success note", tk.on_success_container, tk.success_container },
        .{ "warning note", tk.on_warning_container, tk.warning_container },
        .{ "error note", tk.on_error_container, tk.error_container },
    }) |case| if (contrast(case[1], case[2]) < 4.5) {
        std.debug.print("{s}: {s} has {d:.2}\n", .{ name, case[0], contrast(case[1], case[2]) });
        failed = true;
    };
    // Its knob tells whether a switch is on. The track of one that is off is light in Paper.
    for ([_]ui.Color{ theme.success, theme.track }, [_]bool{ true, strong }) |under, is_asked| if (is_asked and contrast(theme.knob, under) < 3) {
        std.debug.print("{s}: a knob has {d:.2}\n", .{ name, contrast(theme.knob, under) });
        failed = true;
    };
    if (failed) return error.TooFaint;
    // White, whatever the preset.
    try expectEqual(ui.Color.white, theme.danger_text.?);
    try expectEqual(ui.Color.white, tk.on_error);
}

test "text, badges, buttons, rings and borders are legible in every theme, and more so with high contrast" {
    var failed = false;
    for (design.presets) |preset| for ([_]bool{ false, true }) |strong| {
        const sys = preset.withCustomization(.{ .high_contrast = strong });
        try expectEqual(strong, sys.high_contrast);
        var name: [64]u8 = undefined;
        legible(sys, try std.fmt.bufPrint(&name, "{s}{s}", .{ preset.name, if (strong) ", strong" else "" })) catch {
            failed = true;
        };
    };
    try expect(!failed);
}

test "all corners follow the setting" {
    const sharp = design.presets[0].withCustomization(.{ .radius_mode = .sharp });
    const usual = design.presets[0].withCustomization(.{});
    const soft = design.presets[0].withCustomization(.{ .radius_mode = .soft });
    try expectEqual([3]f32{ 4, 6, 8 }, .{ usual.radius_sm, usual.radius, usual.radius_md });
    for ([_][2]design.System{ .{ sharp, usual }, .{ usual, soft } }) |pair| {
        inline for (.{ "radius_sm", "radius", "radius_md" }) |name| try expect(@field(pair[0], name) < @field(pair[1], name));
    }
}

test "less motion is what the user or the system asks for, and stops moving pictures" {
    var p: Preview = undefined;
    try p.start(1040, 1200);
    defer p.deinit();
    const c = &p.tester.ctx;
    try expect(!c.reduced_motion and p.tester.text.images.clock != null);
    p.state.workspace.settings.tab = .accessibility;
    p.shortcut(settings_key);
    try press(&p.tester, "Reduce motion");
    p.frame();
    try expect(c.reduced_motion and p.tester.text.images.clock == null);
    try press(&p.tester, "Reduce motion");
    p.frame();
    try expect(!c.reduced_motion and p.tester.text.images.clock != null);
    // The system's.
    c.reduce_motion = true;
    p.frame();
    try expect(c.reduced_motion and p.tester.text.images.clock == null);
}

test "from right to left, the window is turned around at every width, and nothing is cut off" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    const t = &p.tester;
    ws.show_room = true;
    var found: usize = 0;
    for ([_]f32{ 375, 700, 800, 1040, 1440 }) |width| {
        ws.customization.rtl = false;
        t.resize(width, 720);
        p.frame();
        // Of the shell, the header, and a message.
        const labels = [_]Text{ if (width < design.space.compact_breakpoint) "Media and files" else "Next theme", "More about this room", "Sam" };
        var before: [labels.len]ui.Rect = undefined;
        for (labels, &before) |label, *rect| rect.* = (try find(t, label)).rect;
        const text = t.findText("They follow the notes from yesterday.").?;
        ws.customization.rtl = true;
        p.frame();
        for (labels, before) |label, rect| {
            const after = (try find(t, label)).rect;
            try std.testing.expectApproxEqAbs(width - rect.x - rect.w, after.x, 1.5);
            try std.testing.expectApproxEqAbs(rect.y, after.y, 1.5);
        }
        const turned = t.findText("They follow the notes from yesterday.").?;
        try std.testing.expectApproxEqAbs(width - text.x - text.w, turned.x, 1.5);

        for (std.enums.values(Screen)) |screen| {
            if (screen.needsServer()) continue;
            screen.show(ws, t);
            found += try audit(t, @tagName(screen), .en);
            Screen.away(ws, t, "design");
        }
        for (std.enums.values(Settings.Tab)) |tab| {
            ws.settings.tab = tab;
            p.shortcut(settings_key);
            found += try audit(t, @tagName(tab), .en);
            Screen.away(ws, t, "design");
        }
        p.shortcut(settings_key);
        ws.settings.query.set("s");
        p.frame();
        found += try audit(t, "results in the settings", .en);
        Screen.away(ws, t, "design");
    }
    try expectEqual(0, found);
}

test "with the largest text nothing is cut off, in Italian too, and every text of a screen grows" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    const t = &p.tester;
    ws.show_room = true;
    const small = t.findText("Preview").?;
    var found: usize = 0;
    for ([_]f32{ 1.0, 1.25 }) |scale| {
        ws.customization.font_scale = scale;
        t.resize(1040, 720);
        p.frame();
        if (scale > 1) try expect(t.findText("Preview").?.h > small.h);
    }
    for ([_]i18n.Choice{ .en, .it }) |language| for ([_]f32{ 375, 800, 1040 }) |width| {
        ws.settings.language = language;
        t.resize(width, 720);
        p.frame();
        const locale: i18n.Locale = if (language == .it) .it else .en;
        for (std.enums.values(Screen)) |screen| {
            if (screen.needsServer()) continue;
            screen.show(ws, t);
            found += try audit(t, @tagName(screen), locale);
            Screen.away(ws, t, "design");
        }
        for (std.enums.values(Settings.Tab)) |tab| {
            ws.settings.tab = tab;
            p.shortcut(settings_key);
            found += try audit(t, @tagName(tab), locale);
            Screen.away(ws, t, "design");
        }
        p.shortcut(settings_key);
        ws.settings.query.set("s");
        p.frame();
        found += try audit(t, "results in the settings", locale);
        Screen.away(ws, t, "design");
    };
    try expectEqual(0, found);
}

test "a click still lands on what shows there from right to left, and Tab keeps its order" {
    var p: Preview = undefined;
    try p.start(1040, 1200);
    defer p.deinit();
    const c = &p.tester.ctx;
    const before = try std.testing.allocator.dupe(u64, c.last_focusable_ids.items);
    defer std.testing.allocator.free(before);
    p.state.workspace.settings.tab = .accessibility;
    p.shortcut(settings_key);
    try press(&p.tester, "Right-to-left (RTL) layout");
    p.frame();
    try expect(p.state.workspace.customization.rtl);
    p.shortcut(escape);
    try std.testing.expectEqualSlices(u64, before, c.last_focusable_ids.items);
    try press(&p.tester, "Notifications");
    try expectEqual(.notifications, p.state.workspace.main_view);
}

test "a dialog keeps Tab, and Escape gives the keyboard back to where it was" {
    var p: Preview = undefined;
    try p.start(1040, 720);
    defer p.deinit();
    const ws = &p.state.workspace;
    const t = &p.tester;
    const c = &t.ctx;
    const Way = enum { settings, command_palette, quick_switcher, create_room, create_menu };
    for (std.enums.values(Way)) |way| {
        const origin = (try find(t, "Next theme")).id;
        c.focus = origin;
        p.frame();
        switch (way) {
            .settings => p.shortcut(settings_key),
            .command_palette => p.shortcut(palette_key),
            .quick_switcher => p.shortcut(switcher_key),
            .create_room => ws.create.open(c, .room, null),
            .create_menu => ws.create_menu.open(c, .all),
        }
        p.frame();
        const before = t.ctx.last_focusable_ids.items.len;
        try expect(before > 0);
        for (0..before + 3) |_| {
            t.key(.tab);
            t.settle(0.1);
            try expect(c.focus != origin);
            // All it stops at is what a screen reader finds, and that is only the dialog.
            if (c.focus != 0) try expect(for (try elements(t)) |element| {
                if (element.id == c.focus) break true;
            } else false);
        }
        p.shortcut(escape);
        p.frame();
        try expectEqual(origin, c.focus);
    }
}

test "the keyboard alone runs a command and chooses in the settings" {
    var p: Preview = undefined;
    try p.start(1040, 1200);
    defer p.deinit();
    const t = &p.tester;
    p.shortcut(palette_key);
    t.typeText("notif");
    p.frame();
    t.key(.enter);
    p.frame();
    try expect(!p.state.workspace.command_palette_open);
    try expectEqual(.notifications, p.state.workspace.main_view);

    p.shortcut(settings_key);
    for (0..200) |_| {
        // Tab scrolls to what it reaches.
        for (try elements(t)) |element| {
            if (element.id == t.ctx.focus and std.mem.eql(u8, element.label, "Italiano")) break;
        } else {
            t.key(.tab);
            t.settle(0.05);
            continue;
        }
        break;
    } else return error.NotReached;
    t.key(.enter);
    p.frame();
    try expectEqual(.it, p.state.workspace.settings.language);
}
