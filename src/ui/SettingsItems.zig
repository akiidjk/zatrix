//! The settings as data. A page draws its simple ones from here, and the search finds all of them, so
//! both always have the same. What needs a page of its own, like a list of devices, is a link, and its
//! page says with `System.anchor` where it is.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const i18n = @import("../i18n.zig");
const shortcuts = @import("../shortcuts.zig");
const Settings = @import("Settings.zig");
const Tab = Settings.Tab;
const Text = []const u8;

/// What the settings change.
pub const Env = struct { settings: *Settings, custom: *design.ThemeCustomization, compact: bool };

pub const Item = struct {
    tab: Tab,
    title: i18n.Entry,
    /// Shown below it, and searched.
    about: ?i18n.Entry = null,
    /// Other words that find it.
    more: ?i18n.Entry = null,
    control: Control = .link,
    /// Instead of `about`, for one that depends on a choice.
    hint: ?*const fn (Env, *ui.Context, design.System) Text = null,
    /// Without it, its page always shows it.
    is_shown: ?*const fn (Env) bool = null,
    /// The title of what is next to it, for when its page does not show it.
    under: ?Text = null,

    /// It can be changed wherever it is drawn.
    pub fn isSimple(self: *const Item, env: Env) bool {
        return self.control != .link and self.control != .page and (self.is_shown == null or self.is_shown.?(env));
    }
};

pub const Control = union(enum) {
    /// A page as a whole.
    page,
    link,
    toggle: *const fn (Env) *bool,
    choice: struct {
        names: []const Text,
        /// The index of the value, after a new one is set.
        value: *const fn (Env, ?usize) usize,
    },
    /// A shortcut, which cannot be changed.
    keys: *const fn (design.System) Text,
    /// Draws the title too.
    draw: *const fn (Env, *ui.Context, design.System) void,
};

pub const items = pages ++ [_]Item{
    .{ .tab = .appearance, .title = i18n.both("Theme"), .more = i18n.both("dark light night mode skin") },
    .{ .tab = .appearance, .title = i18n.both("Save theme") },
    .{ .tab = .appearance, .title = i18n.both("Import theme") },
    .{ .tab = .appearance, .title = i18n.both("Follow the system") },
    .{ .tab = .appearance, .title = i18n.both("Colors"), .more = i18n.both("colours") },
    .{ .tab = .appearance, .title = i18n.both("Ready-made accents") },
    .{ .tab = .appearance, .title = i18n.both("Spacing"), .more = i18n.both("density padding"), .control = choice(.custom, "density", &.{ i18n.mark("Compact"), i18n.mark("Default"), i18n.mark("Spacious") }) },
    .{ .tab = .appearance, .title = i18n.both("Corner radius"), .more = i18n.both("rounded edges border"), .control = choice(.custom, "radius_mode", &.{ i18n.mark("Sharp"), i18n.mark("Default"), i18n.mark("Soft") }) },
    .{ .tab = .appearance, .title = i18n.both("Compact room list"), .about = i18n.both("One line for each room, with smaller pictures, in a narrower list."), .control = toggle(.settings, "compact_sidebar") },
    .{ .tab = .appearance, .title = i18n.both("Text size"), .more = i18n.both("font zoom bigger smaller letters"), .control = .{ .draw = &textSize } },
    // Each language has its own name, so that who cannot read the current one finds theirs.
    .{ .tab = .appearance, .title = i18n.both("Language"), .more = i18n.both("translation locale"), .control = choice(.settings, "language", &.{ i18n.mark("System"), "English", "Italiano" }) },
    .{ .tab = .chat, .title = i18n.both("Enter sends the message"), .about = i18n.both("Shift+Enter starts a new line."), .more = i18n.both("return key send newline"), .control = toggle(.chat, "enter_sends"), .hint = &enterHint },
    .{ .tab = .chat, .title = i18n.both("Check spelling"), .about = i18n.both("Underlines wrong words while you write, with the dictionary of this computer."), .more = i18n.both("spellcheck spellchecker dictionary typos"), .control = toggle(.settings, "spellcheck"), .hint = &spellingHint },
    .{ .tab = .chat, .title = i18n.both("Show avatars"), .control = toggle(.chat, "avatars") },
    .{ .tab = .chat, .title = i18n.both("Group messages of the same author"), .control = toggle(.chat, "grouped") },
    .{ .tab = .chat, .title = i18n.both("Format Markdown"), .about = i18n.both("Bold, lists, code, quotes and links. Otherwise texts show as they were typed."), .control = toggle(.chat, "markdown") },
    .{ .tab = .chat, .title = i18n.both("Show actions under the pointer"), .about = i18n.both("They are always in the menu of a message: right-click it."), .control = toggle(.chat, "hover_actions") },
    .{ .tab = .chat, .title = i18n.both("Load pictures automatically"), .about = i18n.both("Up to 8 MB each, once they are in view."), .more = i18n.both("images photos download data"), .control = toggle(.chat, "auto_pictures") },
    .{ .tab = .chat, .title = i18n.both("Largest size"), .about = i18n.both("Pictures"), .control = choice(.chat, "picture_size", &.{ i18n.mark("Small"), i18n.mark("Medium"), i18n.mark("Large") }) },
    .{ .tab = .chat, .title = i18n.both("Clock"), .more = i18n.both("am pm hours timestamps"), .control = choice(.clock, "hours", &.{ i18n.mark("24 hours"), i18n.mark("12 hours") }) },
    .{ .tab = .chat, .title = i18n.both("Time zone"), .control = choice(.clock, "zone", &.{ i18n.mark("This computer"), i18n.mark("UTC") }) },
    .{ .tab = .chat, .title = i18n.both("Room list"), .about = i18n.both("Low priority is always last. Click a heading in the list to fold its rooms, or drag it to another place.") },
    .{ .tab = .packs, .title = i18n.both("Emojis") },
    .{ .tab = .packs, .title = i18n.both("Stickers") },
    .{ .tab = .packs, .title = i18n.both("From rooms and Spaces") },
    .{ .tab = .account, .title = i18n.both("Change picture…"), .more = i18n.both("avatar photo profile") },
    .{ .tab = .account, .title = i18n.both("Display name"), .more = i18n.both("nickname username") },
    .{ .tab = .account, .title = i18n.both("Status") },
    .{ .tab = .account, .title = i18n.both("Status message"), .under = "Status" },
    .{ .tab = .account, .title = i18n.both("Email addresses and phone numbers"), .about = i18n.both("You can use them to get back into your account. They are not shown to other people."), .more = i18n.both("e-mail mail contacts telephone"), .under = "Password" },
    .{ .tab = .account, .title = i18n.both("Password"), .about = i18n.both("Choose a new password for your account."), .more = i18n.both("login security") },
    .{ .tab = .account, .title = i18n.both("Deactivate account"), .about = i18n.both("Ends your account for good. This cannot be undone."), .more = i18n.both("delete close remove account"), .under = "Password" },
    .{ .tab = .account, .title = i18n.both("Sign out of Zatrix"), .about = i18n.both("Rooms stay stored on this device, without encryption, after you sign out."), .more = i18n.both("log out logout leave") },
    .{ .tab = .encryption, .title = i18n.both("Set up encryption") },
    .{ .tab = .encryption, .title = i18n.both("Verify this device") },
    .{ .tab = .encryption, .title = i18n.both("Recovery key"), .more = i18n.both("security key backup passphrase") },
    .{ .tab = .encryption, .title = i18n.both("Turn on key backup") },
    .{ .tab = .encryption, .title = i18n.both("Back up now") },
    .{ .tab = .encryption, .title = i18n.both("Recover encrypted history") },
    .{ .tab = .encryption, .title = i18n.both("Export room keys…"), .about = i18n.both("Room key file"), .more = i18n.both("save file") },
    .{ .tab = .encryption, .title = i18n.both("Import room keys…"), .about = i18n.both("Room key file"), .more = i18n.both("load file") },
    .{ .tab = .devices, .title = i18n.both("Your devices"), .more = i18n.both("sessions logins") },
    .{ .tab = .devices, .title = i18n.both("Device name"), .more = i18n.both("rename") },
    .{ .tab = .devices, .title = i18n.both("Remove all other devices…") },
    .{ .tab = .devices, .title = i18n.both("Link a new device…") },
    .{ .tab = .notifications, .title = i18n.both("Desktop notifications"), .more = i18n.both("alerts popup banner"), .control = toggle(.settings, "desktop_notifications"), .is_shown = &hasNotifications },
    .{ .tab = .notifications, .title = i18n.both("Notification sounds"), .more = i18n.both("mute silence audio ring"), .control = toggle(.settings, "notification_sounds"), .is_shown = &hasNotifications },
    .{ .tab = .notifications, .title = i18n.both("Show sender name"), .control = .{ .draw = &showSender }, .is_shown = &hasNotifications },
    .{ .tab = .notifications, .title = i18n.both("Show message preview"), .control = .{ .draw = &showText }, .is_shown = &hasNotifications },
    .{ .tab = .notifications, .title = i18n.both("Rooms"), .about = i18n.both("Choose for each room what notifies you.") },
    .{ .tab = .calls, .title = i18n.both("Microphone"), .more = i18n.both("mic input headset") },
    .{ .tab = .calls, .title = i18n.both("Speaker"), .more = i18n.both("output headphones volume") },
    .{ .tab = .calls, .title = i18n.both("Camera"), .more = i18n.both("webcam video") },
    .{ .tab = .calls, .title = i18n.both("Test microphone and camera") },
    .{ .tab = .calls, .title = i18n.both("Open voice rooms in call view instead of chat"), .control = toggle(.calls, "open_voice_view") },
    .{ .tab = .calls, .title = i18n.both("Start video calls with the camera off"), .control = toggle(.calls, "camera_off") },
    .{ .tab = .calls, .title = i18n.both("Ring for incoming calls"), .control = toggle(.calls, "ringtone") },
    .{ .tab = .calls, .title = i18n.both("Always use a relay"), .about = i18n.both("A relay hides the network address of this device from the other person. Calls fail if your homeserver offers none."), .more = i18n.both("turn ip address privacy"), .control = toggle(.calls, "relay_only") },
    .{ .tab = .accessibility, .title = i18n.both("High contrast borders"), .more = i18n.both("visibility legibility"), .control = toggle(.custom, "high_contrast") },
    .{ .tab = .accessibility, .title = i18n.both("Reduce motion"), .more = i18n.both("animations"), .control = toggle(.custom, "reduced_motion") },
    .{ .tab = .accessibility, .title = i18n.both("Right-to-left (RTL) layout"), .control = toggle(.custom, "rtl") },
    .{ .tab = .shortcuts, .title = i18n.both("Quick switcher"), .control = keys("K") },
    .{ .tab = .shortcuts, .title = i18n.both("Previous / next room"), .control = words("Alt+Up / Alt+Down") },
    .{ .tab = .shortcuts, .title = i18n.both("Previous / next unread room"), .control = words("Alt+Shift+Up / Down") },
    .{ .tab = .shortcuts, .title = i18n.both("Mention a member"), .control = .{ .keys = &at } },
    .{ .tab = .shortcuts, .title = i18n.both("Command palette"), .control = keys("Shift+P") },
    .{ .tab = .shortcuts, .title = i18n.both("Find in the open room, or search messages"), .control = keys("F") },
    .{ .tab = .shortcuts, .title = i18n.both("Commands (at the start of a message)"), .control = .{ .keys = &slash } },
    .{ .tab = .shortcuts, .title = i18n.both("Correct the word at the cursor"), .control = .{ .keys = &spellingKey } },
    .{ .tab = .shortcuts, .title = i18n.both("Filter rooms"), .control = keys("Shift+F") },
    .{ .tab = .shortcuts, .title = i18n.both("Open settings"), .control = keys(",") },
    .{ .tab = .shortcuts, .title = i18n.both("Menu of what has the keyboard"), .control = words("Shift+F10") },
    .{ .tab = .shortcuts, .title = i18n.both("Close what is open"), .control = words("Escape") },
    .{ .tab = .shortcuts, .title = i18n.both("Edit your last message (nothing typed)"), .control = words("Up") },
    .{ .tab = .privacy, .title = i18n.both("Send read receipts"), .more = i18n.both("seen read confirmation"), .control = toggle(.settings, "send_read_receipts") },
    .{ .tab = .privacy, .title = i18n.both("Show typing indicators"), .more = i18n.both("is writing"), .control = toggle(.settings, "show_typing") },
    .{ .tab = .privacy, .title = i18n.both("Link previews"), .about = i18n.both("Your homeserver opens the linked page, not this device."), .more = i18n.both("url preview embed"), .control = toggle(.settings, "show_link_previews") },
    .{ .tab = .privacy, .title = i18n.both("Link previews in encrypted rooms"), .about = i18n.both("Your homeserver opens those pages too, and so learns the links that are encrypted otherwise."), .control = toggle(.settings, "encrypted_link_previews"), .is_shown = &hasLinkPreviews, .under = "Link previews" },
    .{ .tab = .privacy, .title = i18n.both("Ignored users"), .about = i18n.both("You do not see their messages and invites, on all your devices. They are not told. Click a name in a room to ignore someone."), .more = i18n.both("blocked block mute people") },
    .{ .tab = .connection, .title = i18n.both("Updating conversations"), .more = i18n.both("sync offline reconnect network") },
    .{ .tab = .connection, .title = i18n.both("Encryption keys"), .under = "Updating conversations" },
    .{ .tab = .connection, .title = i18n.both("Messages waiting to be sent"), .more = i18n.both("outbox unsent queue") },
    .{ .tab = .feedback, .title = i18n.both("Bug report") },
} ++ actions;

const pages = blk: {
    var all: [Settings.all_tabs.len]Item = undefined;
    for (&all, Settings.all_tabs) |*item, tab| item.* = .{ .tab = tab, .title = i18n.both(tab.label()), .control = .page };
    break :blk all;
};

const actions = blk: {
    const values = std.enums.values(shortcuts.Action);
    var all: [values.len]Item = undefined;
    for (&all, values) |*item, action| item.* = .{ .tab = .shortcuts, .title = i18n.both(action.label()), .control = .{ .keys = &struct {
        fn of(sys: design.System) Text {
            return action.keys(sys.os);
        }
    }.of } };
    break :blk all;
};

/// The one with this title on the page. A page that asks for what is not declared does not compile.
pub fn get(comptime tab: Tab, comptime title: Text) *const Item {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (&items) |*item| if (item.tab == tab and std.mem.eql(u8, item.title.source, title)) break :blk item;
        @compileError("no setting in src/ui/SettingsItems.zig for: " ++ title);
    };
}

const Root = enum { settings, custom, chat, clock, calls };

fn rootOf(comptime root: Root, env: Env) switch (root) {
    .settings => *Settings,
    .custom => *design.ThemeCustomization,
    .chat => *design.Chat,
    .clock => *@FieldType(design.Chat, "clock"),
    .calls => *@FieldType(Settings, "calls"),
} {
    return switch (root) {
        .settings => env.settings,
        .custom => env.custom,
        .chat => &env.custom.chat,
        .clock => &env.custom.chat.clock,
        .calls => &env.settings.calls,
    };
}

fn toggle(comptime root: Root, comptime name: Text) Control {
    return .{ .toggle = &struct {
        fn of(env: Env) *bool {
            return &@field(rootOf(root, env), name);
        }
    }.of };
}

/// Of one choice.
pub const max_names = 4;

/// Of an enum, whose names are in its order.
fn choice(comptime root: Root, comptime name: Text, comptime names: []const Text) Control {
    if (names.len > max_names) @compileError("more values than max_names: " ++ name);
    return .{ .choice = .{ .names = names, .value = &struct {
        fn of(env: Env, next: ?usize) usize {
            const value = &@field(rootOf(root, env), name);
            if (comptime std.enums.values(@TypeOf(value.*)).len != names.len) @compileError("not all values of " ++ name ++ " have a name");
            if (next) |index| value.* = @fromBackingInt(@intCast(index));
            return @backingInt(value.*);
        }
    }.of } };
}

fn keys(comptime combination: Text) Control {
    return .{ .keys = &struct {
        fn of(sys: design.System) Text {
            return sys.keys(combination);
        }
    }.of };
}

fn words(comptime source: Text) Control {
    return .{ .keys = &struct {
        fn of(sys: design.System) Text {
            return sys.t(source);
        }
    }.of };
}

fn at(_: design.System) Text {
    return "@";
}

fn slash(_: design.System) Text {
    return "/";
}

fn spellingKey(sys: design.System) Text {
    return if (shortcuts.spellingKey(sys.os) == ';') sys.keys(";") else sys.keys(".");
}

fn enterHint(env: Env, c: *ui.Context, sys: design.System) Text {
    return if (env.custom.chat.enter_sends) sys.t("Shift+Enter starts a new line.") else sys.fmt(c, "{s} sends. Enter starts a new line.", .{sys.keys("Enter")});
}

fn spellingHint(env: Env, _: *ui.Context, sys: design.System) Text {
    return if (env.settings.spellcheck and env.settings.system_spelling == .unavailable)
        sys.t("There is no dictionary for your language on this computer, so spelling is not checked.")
    else
        sys.t("Underlines wrong words while you write, with the dictionary of this computer.");
}

fn hasNotifications(env: Env) bool {
    return env.settings.system_notifications != .unavailable;
}

fn hasLinkPreviews(env: Env) bool {
    return env.settings.show_link_previews;
}

fn showSender(env: Env, c: *ui.Context, sys: design.System) void {
    const mode = &env.settings.notification_mode;
    var is_on = mode.* >= 1;
    // The text says little without who wrote it.
    if (design.toggle(c, sys, sys.t("Show sender name"), &is_on)) mode.* = @intFromBool(is_on);
}

fn showText(env: Env, c: *ui.Context, sys: design.System) void {
    const mode = &env.settings.notification_mode;
    var is_on = mode.* == 2;
    if (design.toggle(c, sys, sys.t("Show message preview"), &is_on)) mode.* = if (is_on) 2 else 1;
    if (mode.* == 2) ui.text(c, sys.t("The system may store notification text, including text of encrypted messages."), .{ .size = sys.size(.label), .color = sys.tokens.warning, .wrap = true });
}

fn textSize(env: Env, c: *ui.Context, sys: design.System) void {
    const scale = &env.custom.font_scale;
    const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
    ui.text(c, sys.t("Text size"), .{ .size = sys.size(.body), .weight = .semibold });
    ui.text(c, c.print("{d}px", .{@as(i32, @intFromFloat(@round(13.0 * scale.*)))}), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    top.end();
    const line = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer line.end();
    const before = scale.*;
    // The keyboard cannot move a slider.
    if (design.iconButton(c, "text-smaller", .chevron_down, false, sys, sys.t("Smaller text"))) scale.* = @max(0.85, before - 0.05);
    _ = ui.slider(c, scale, .{ .min = 0.85, .max = 1.25, .width = .fill, .label = sys.t("Text size") });
    if (design.iconButton(c, "text-larger", .chevron_up, false, sys, sys.t("Larger text"))) scale.* = @min(1.25, before + 0.05);
    if (scale.* != before) {
        env.settings.saved_notice = true;
        c.changed = true;
    }
}

/// The items with a word that starts like each one of `term`, in any order: first those that are called
/// so, then pages, then those whose title has all words, then the ones whose title has some.
pub const Results = struct {
    found: [items.len]*const Item = undefined,
    len: usize = 0,

    pub fn of(sys: design.System, term: Text) Results {
        var ranks: [items.len]?u3 = undefined;
        for (&ranks, &items) |*to, *item| to.* = rank(sys, item, term);
        var self: Results = .{};
        for (0..5) |wanted| for (ranks, &items) |known, *item| if (known == @as(u3, @intCast(wanted))) {
            self.found[self.len] = item;
            self.len += 1;
        };
        return self;
    }

    pub fn slice(self: *const Results) []const *const Item {
        return self.found[0..self.len];
    }
};

fn rank(sys: design.System, item: *const Item, term: Text) ?u3 {
    var all: usize = 0;
    var in_title: usize = 0;
    var parts = std.mem.tokenizeAny(u8, term, " \t\r\n");
    while (parts.next()) |word| : (all += 1) {
        if (hasEither(item.title, word)) in_title += 1 else if (!hasBeside(sys, item, word)) return null;
    }
    if (all == 0) return null;
    if (isCalled(item.title.source, term) or isCalled(item.title.italian, term)) return 0;
    if (in_title == all) return if (item.control == .page) 1 else 2;
    return if (in_title > 0) 3 else 4;
}

fn hasBeside(sys: design.System, item: *const Item, word: Text) bool {
    if (item.about) |about| if (hasWord(sys.locale.of(about), word)) return true;
    if (item.more) |more| if (hasEither(more, word)) return true;
    for (&pages) |*page| if (page.tab == item.tab and hasEither(page.title, word)) return true;
    return switch (item.control) {
        .keys => |get_keys| hasWord(get_keys(sys), word),
        .choice => |values| for (values.names) |name| {
            if (hasWord(sys.tr(name), word)) break true;
        } else false,
        else => false,
    };
}

/// Many know the English name of something.
fn hasEither(entry: i18n.Entry, word: Text) bool {
    return hasWord(entry.source, word) or hasWord(entry.italian, word);
}

fn isCalled(title: Text, term: Text) bool {
    const view = std.unicode.Utf8View.init(title) catch return false;
    const wanted = std.unicode.Utf8View.init(term) catch return false;
    var letters: Letters = .{ .points = view.iterator() };
    var others: Letters = .{ .points = wanted.iterator() };
    while (letters.next()) |letter| if (others.next() != letter) return false;
    return others.next() == null;
}

fn hasWord(text: Text, start: Text) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    const wanted = std.unicode.Utf8View.init(start) catch return false;
    var letters: Letters = .{ .points = view.iterator() };
    var is_inside = false;
    while (true) {
        var rest = letters;
        const letter = letters.next() orelse return false;
        if (!is_inside) {
            var word: Letters = .{ .points = wanted.iterator() };
            while (word.next()) |next| {
                if (rest.next() != next) break;
            } else return true;
        }
        // Not the signs like … and ’.
        is_inside = letter < 0x80 and std.ascii.isAlphanumeric(@intCast(letter)) or letter >= 0xC0 and letter < 0x2000;
    }
}

/// Small letters without the accents of Western Europe, so that "accessibilita" finds "Accessibilità".
const Letters = struct {
    points: std.unicode.Utf8Iterator,

    fn next(self: *Letters) ?u31 {
        while (self.points.nextCodepoint()) |point| {
            const small = switch (point) {
                'A'...'Z', 0xC0...0xD6, 0xD8...0xDE => point + 32,
                else => point,
            };
            return switch (small) {
                0xE0...0xE5 => 'a',
                0xE7 => 'c',
                0xE8...0xEB => 'e',
                0xEC...0xEF => 'i',
                0xF1 => 'n',
                0xF2...0xF6 => 'o',
                0xF9...0xFC => 'u',
                0x2019 => '\'',
                // An accent on its own, as macOS can write them.
                0x300...0x36F => continue,
                else => small,
            };
        }
        return null;
    }
};

test "a setting is found by the start of its words, in any order, without case and accents" {
    var it = design.presets[0];
    it.locale = .it;
    for ([_]struct { Text, Tab, Text }{
        .{ "ACCESSIBILITA", .accessibility, "Accessibility" },
        .{ "accessibilita\u{300}", .accessibility, "Accessibility" },
        .{ "stickers", .packs, "Stickers" },
        .{ "notifiche", .notifications, "Notifications" },
        .{ "testo dim", .appearance, "Text size" },
        .{ "tema scuro", .appearance, "Theme" },
        .{ "dark theme", .appearance, "Theme" },
        .{ "inglese", .appearance, "Language" },
        .{ "sottolinea", .chat, "Check spelling" },
        .{ "ctrl+k", .shortcuts, "Quick switcher" },
        .{ "nuova password", .account, "Password" },
        .{ "esporta chiavi", .encryption, "Export room keys…" },
    }) |case| {
        const results: Results = .of(it, case[0]);
        errdefer std.debug.print("not first: {s}\n", .{case[0]});
        try std.testing.expect(results.len > 0);
        try std.testing.expectEqual(case[1], results.found[0].tab);
        try std.testing.expectEqualStrings(case[2], results.found[0].title.source);
    }
    for ([_]Text{ "esto", "  ", "", "\xff", "tema qqq" }) |term| try std.testing.expectEqual(0, Results.of(it, term).len);
}

test "no page has two settings of the same name, and each stands next to one that is there" {
    for (&items, 0..) |*item, index| {
        for (items[index + 1 ..]) |*other| if (item.tab == other.tab and item.control != .page) try std.testing.expect(!std.mem.eql(u8, item.title.source, other.title.source));
        const under = item.under orelse continue;
        for (&items) |*other| {
            if (item.tab == other.tab and std.mem.eql(u8, other.title.source, under)) break;
        } else return error.NothingThere;
    }
}
