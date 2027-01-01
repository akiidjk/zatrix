const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const EncryptionSetup = @import("EncryptionSetup.zig");
const Profile = @import("Profile.zig");
const Avatars = @import("Avatars.zig");
const Dialog = @import("Dialog.zig");
const ConnectionStates = @import("ConnectionStates.zig");
const Devices = @import("Devices.zig");
const Dropdown = @import("Dropdown.zig");
const Notifications = @import("Notifications.zig");
const Presence = @import("Presence.zig");
const AccountSecurity = @import("AccountSecurity.zig");
const Contacts = @import("Contacts.zig");
const OwnDevices = @import("OwnDevices.zig");
const Verification = @import("Verification.zig");
const PushRules = @import("../client/PushRules.zig");
const Sections = @import("Sections.zig");
const Sidebars = @import("Sidebars.zig");
const OwnColor = @import("OwnColor.zig");
const CallSettings = @import("CallSettings.zig");
const Spellcheck = @import("Spellcheck.zig");
const shortcuts = @import("../shortcuts.zig");
const Feedback = @import("Feedback.zig");
const PackEditor = @import("PackEditor.zig");
const SettingsItems = @import("SettingsItems.zig");
const Controller = @import("../calls/Controller.zig");
const Palette = design.Palette;
const Settings = @This();

pub const Tab = enum(usize) {
    appearance = 0,
    account = 1,
    notifications = 2,
    accessibility = 3,
    shortcuts = 4,
    privacy = 5,
    chat = 6,
    connection = 7,
    encryption = 8,
    devices = 9,
    calls = 10,
    feedback = 11,
    packs = 12,

    pub fn label(self: Tab) []const u8 {
        return switch (self) {
            .appearance => i18n.mark("Appearance"),
            .account => i18n.mark("Account"),
            .encryption => i18n.mark("Encryption"),
            .devices => i18n.mark("Devices"),
            .calls => i18n.mark("Audio & Video"),
            .notifications => i18n.mark("Notifications"),
            .accessibility => i18n.mark("Accessibility"),
            .shortcuts => i18n.mark("Keyboard shortcuts"),
            .privacy => i18n.mark("Privacy"),
            .chat => i18n.mark("Chat"),
            .connection => i18n.mark("Connection"),
            .feedback => i18n.mark("Report a bug & Feedback"),
            .packs => i18n.mark("Emojis and stickers"),
        };
    }

    pub fn shortLabel(self: Tab) []const u8 {
        return switch (self) {
            .appearance => i18n.mark("Appearance"),
            .account => i18n.mark("Account"),
            .encryption => i18n.mark("Encryption"),
            .devices => i18n.mark("Devices"),
            .calls => i18n.mark("Audio & Video"),
            .notifications => i18n.mark("Notifications"),
            .accessibility => i18n.mark("Accessibility"),
            .shortcuts => i18n.mark("Shortcuts"),
            .privacy => i18n.mark("Privacy"),
            .chat => i18n.mark("Chat"),
            .connection => i18n.mark("Connection"),
            .feedback => i18n.mark("Feedback"),
            .packs => i18n.mark("Emojis and stickers"),
        };
    }

    fn iconKind(self: Tab) design.Icon {
        return switch (self) {
            .appearance => .palette,
            .account => .users,
            .encryption => .shield,
            .devices => .monitor,
            .calls => .video,
            .notifications => .bell,
            .accessibility => .contrast,
            .shortcuts => .keyboard,
            .privacy => .eye_off,
            .chat => .forum,
            .connection => .link,
            .feedback => .bug,
            .packs => .smile,
        };
    }
};

pub const E2EEState = struct {
    status: Inbox.Crypto.Status = .disabled,
    /// Set for a signed-in session.
    setup: ?*EncryptionSetup = null,
    /// Set for a signed-in session.
    verification: ?*Verification = null,
    worker: ?*Inbox.Worker = null,
    /// Set for a signed-in session, like `avatars`.
    profile: ?*Profile = null,
    avatars: ?*Avatars = null,
    /// Set for a signed-in session.
    presence: ?*Presence = null,
    /// Set for a signed-in session.
    contacts: ?*Contacts = null,
    /// Set for a signed-in session, like `io`.
    packs: ?*PackEditor = null,
    io: ?std.Io = null,
    notice: ?[]const u8 = null,
    notice_failed: bool = false,
    rooms: []const Inbox.Room = &.{},
    /// Those of the user, once they are read.
    devices: ?[]const Device = null,
    device_id: []const u8 = "",
    management: OwnDevices.Management = .checking,
    can_link: bool = false,
    devices_failure: ?Inbox.Action.Failure.Kind = null,
    now_ms: i64 = 0,
    connection: ConnectionStates.Status = .{},
    /// Set for a signed-in session.
    calls: ?*Controller = null,
};

const Device = Devices.Device;

pub const Action = union(enum) {
    none,
    close,
    sign_out,
    retry_crypto,
    retry_connection,
    devices: Devices.Action,
    account: AccountSecurity.Asked,
    set_room_notifications: struct {
        room_id: []const u8,
        mode: PushRules.Mode,
    },
    /// Shows again what the user with this ID writes.
    unignore: []const u8,
};

is_open: bool = false,
tab: Tab = .appearance,
devices: Devices = .{},
/// What notifies in a room, by its ID.
room_mode: Dropdown = .{},
desktop_notifications: bool = true,
notification_sounds: bool = true,
notification_mode: usize = 0,
/// Set by the workspace from the notification adapter.
system_notifications: enum { available, unavailable, failing } = .unavailable,
/// Set by the workspace from the dictionary.
system_spelling: Spellcheck.Status = .opening,
spellcheck: bool = true,
send_read_receipts: bool = true,
show_typing: bool = true,
show_link_previews: bool = true,
encrypted_link_previews: bool = false,
sections: Sections.Choices = .{},
/// The room list is narrower and has a single line for each room.
compact_sidebar: bool = false,
sidebars: Sidebars.Choices = .{},
/// The filters over the room list are shown.
list_filters: bool = true,
themes: Palette.Saved = .{},
calls: CallSettings.Choices = .{},
/// What is open over the themes.
theme_form: enum { none, save, import } = .none,
theme_input: ui.TextBuffer = .{},
theme_notice: []const u8 = "",
/// The color that is being changed.
part: ?Palette.Part = null,
/// The accent is being changed below the ready-made ones. Only one picker is open.
picks_accent: bool = false,
picker: OwnColor.Picker = .{},
saved_notice: bool = false,
/// The question before the appearance is reset.
asks_reset: bool = false,
language: i18n.Choice = .system,
feedback: Feedback = .{},
/// The choices could not be written to disk.
save_failed: bool = false,
/// What is looked for in the settings. Its results take the place of the page.
query: ui.TextBuffer = .{},
/// The chosen result, until its page has been laid out and scrolls there.
reveal: ?*const SettingsItems.Item = null,
/// The page does not show it yet, as its account may still be read.
waiting: ?struct { since: f64, offset: ?f32 = null } = null,
/// Of the term whose results show.
results_of: u64 = 0,

pub const all_tabs = [_]Tab{ .appearance, .chat, .packs, .account, .encryption, .devices, .notifications, .calls, .accessibility, .shortcuts, .privacy, .connection, .feedback };

/// What outlives the session and the program.
pub const Choices = struct {
    desktop_notifications: bool = true,
    notification_sounds: bool = true,
    notification_mode: usize = 0,
    spellcheck: bool = true,
    send_read_receipts: bool = true,
    show_typing: bool = true,
    show_link_previews: bool = true,
    encrypted_link_previews: bool = false,
    sections: Sections.Choices = .{},
    compact_sidebar: bool = false,
    sidebars: Sidebars.Choices = .{},
    list_filters: bool = true,
    themes: Palette.Saved = .{},
    calls: CallSettings.Choices = .{},
    language: i18n.Choice = .system,
};

pub fn deinit(self: *Settings) void {
    self.theme_input.deinit();
    self.query.deinit();
    self.picker.deinit();
    self.devices.deinit();
}

pub fn choices(self: *const Settings) Choices {
    var now: Choices = .{};
    inline for (comptime std.meta.fieldNames(Choices)) |name| @field(now, name) = @field(self, name);
    return now;
}

pub fn choose(self: *Settings, next: Choices) void {
    inline for (comptime std.meta.fieldNames(Choices)) |name| @field(self, name) = @field(next, name);
}

pub fn view(
    self: *Settings,
    c: *ui.Context,
    sys: design.System,
    preset: *usize,
    custom: *design.ThemeCustomization,
    user_id: []const u8,
    is_preview: bool,
    e2ee: E2EEState,
) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    // What is open over the page goes first.
    if (self.room_mode.at != null and c.shortcut(.{ .key = ui.Shortcut.escape })) self.room_mode.close(c);
    if (self.asks_reset and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        self.asks_reset = false;
        c.changed = true;
    }
    // It hides the page with its forms.
    if (self.term().len > 0 and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        self.query.set("");
        c.changed = true;
    }
    if (self.theme_form != .none and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        self.theme_form = .none;
        c.changed = true;
    }
    if (self.tab == .packs) if (e2ee.packs) |packs| if (packs.form != .none and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        _ = packs.escape();
        c.changed = true;
    };
    var dialog = Dialog.begin(c, sys, .{ .key = "settings", .title = sys.fmt(c, "Settings / {s}", .{sys.tr(self.tab.label())}), .size = .wide, .scroll = false });

    if (compact) {
        const top = ui.div(c).wFull().px(10).pt(8).bg(tk.surface_low);
        self.viewSearch(c, sys);
        top.end();
        const tabs_bar = ui.div(c).row().wFull().px(10).py(8).gap(6).wrapRows(6).bg(tk.surface_low);
        for (all_tabs) |t| {
            if (design.tabButton(c, c.print("stab-m:{s}", .{@tagName(t)}), sys.tr(t.shortLabel()), self.tab == t, sys)) self.openTab(c, t, null);
        }
        tabs_bar.end();
        design.hLine(c, tk.outline_variant);
    }

    // The one of the workspace is under this dialog.
    if (e2ee.verification) |verification| verification.banner(c, sys, .{ .worker = e2ee.worker.?, .devices = e2ee.devices });

    // Above what scrolls, so that it is in view on a long tab.
    if (e2ee.notice) |msg| {
        ui.key(c, "set-notice");
        const bar = ui.div(c).wFull().px(if (compact) 14 else 24).py(8).bg(tk.surface_low);
        ui.text(c, msg, .{ .size = sys.size(.label), .color = if (e2ee.notice_failed) tk.warning else tk.info, .wrap = true });
        bar.end();
        design.hLine(c, tk.outline_variant);
    }

    // The key keeps the scroll position when the notice comes and goes.
    ui.key(c, "set-body");
    const body = ui.div(c).row().wFull().grow().bg(sys.theme.background);

    if (!compact) {
        const nav = ui.div(c).column().w(230).hFull().bg(tk.surface_low).p(10).gap(4);
        self.viewSearch(c, sys);
        // Only the pages scroll, so that the sign-out stays in view in a low window.
        // The rows are low enough for all of them to show at the usual height, 720.
        const pages = ui.div(c).column().wFull().grow().scrollY().gap(2);
        for (all_tabs) |t| {
            ui.key(c, c.print("stab:{s}", .{@tagName(t)}));
            const active = self.tab == t;
            var item = ui.div(c).row().wFull().px(10).py(5).gap(9).itemsCenter().rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).hover(tk.surface_high).control();
            if (active) item = item.border(tk.outline_variant).borderW(1);
            design.icon(c, t.iconKind(), 15, if (active) sys.theme.text else tk.on_surface_variant);
            ui.text(c, sys.tr(t.shortLabel()), .{ .size = sys.size(.body), .weight = if (active) .semibold else .medium, .color = if (active) sys.theme.text else tk.on_surface_variant });
            item.end();
            ui.access.describe(c, item.index, .{ .role = .tab, .label = sys.tr(t.shortLabel()), .selected = active });
            if (c.interact(item.index, .{ .focusable = true }).clicked) self.openTab(c, t, null);
        }
        pages.end();
        design.hLine(c, tk.outline_variant);
        {
            const blocked = if (e2ee.setup) |setup| setup.blocksSignOut() else false;
            const out_label: []const u8 = if (is_preview) sys.t("Exit preview") else sys.t("Sign out");
            ui.key(c, "stab-signout");
            var item = ui.div(c).row().wFull().px(10).py(8).gap(9).itemsCenter().rounded(sys.radius).opacity(if (blocked) 0.45 else 1);
            if (blocked) {
                item = item.tooltip(sys.t("Wait until the key backup is set up."), .{});
            } else {
                item = item.hover(tk.error_container).control();
            }
            ui.access.describe(c, item.index, .{ .role = .button, .label = out_label, .enabled = !blocked });
            const hit = if (!blocked) c.interact(item.index, .{ .focusable = true }) else null;
            design.icon(c, .log_out, 15, tk.@"error");
            ui.text(c, out_label, .{ .size = sys.size(.body), .weight = .medium, .color = tk.@"error" });
            item.end();
            if (blocked) ui.text(c, sys.t("Wait until the key backup is set up."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
            if (hit) |h| if (h.clicked) {
                action = .sign_out;
                c.changed = true;
            };
        }
        design.hLine(c, tk.outline_variant);
        const foot = ui.div(c).column().wFull().pt(8).gap(2);
        ui.text(c, design.clip(design.localpart(user_id)), .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
        const unverified = count: {
            var n: usize = 0;
            for (e2ee.devices orelse &.{}) |device| n += @intFromBool(!device.isTrusted() and device.trust() != .unknown);
            break :count n;
        };
        ui.text(c, if (is_preview) sys.t("Preview session") else if (e2ee.devices) |devices| c.print("{s}{s}", .{
            sys.count(c, devices.len, "1 device", "{d} devices"),
            if (unverified > 0) sys.fmt(c, " · {d} unverified", .{unverified}) else "",
        }) else sys.t("Active session"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        foot.end();
        nav.end();
        design.vLine(c, tk.outline_variant);
    }

    // Active settings panel
    const is_searching = self.term().len > 0;
    ui.key(c, if (is_searching) "set-results" else "set-page");
    const scroll = ui.div(c).column().grow().hFull().scrollY().p(if (compact) 14 else 24).gap(20);
    const inner = ui.div(c).column().wFull().maxW(760).gap(20);

    const env: SettingsItems.Env = .{ .settings = self, .custom = custom, .compact = compact };
    var target: ?design.Target = if (self.reveal) |item| .{ .title = if (item.control == .page) "" else item.title.source, .under = item.under } else null;
    if (is_searching) {
        const term_hash = std.hash.Wyhash.hash(0, self.term());
        if (self.results_of != term_hash) ui.setScrollOffset(c, scroll.id(), .y, 0);
        self.results_of = term_hash;
        viewResults(c, sys, env);
    } else {
        var page = sys;
        if (target) |*wanted| page.target = wanted;
        const asked = self.viewPage(c, page, preset, custom, user_id, is_preview, e2ee, compact);
        if (asked != .none) action = asked;
    }
    inner.end();
    scroll.end();
    if (!is_searching) if (target) |wanted| self.scrollTo(c, scroll, wanted);
    body.end();

    dialog.footer(c, sys);
    if (self.tab == .appearance and ui.button(c, sys.t("Reset appearance…"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) {
        self.asks_reset = true;
        c.changed = true;
    }
    ui.spacer(c);
    if (self.save_failed) {
        design.statusChip(c, sys, sys.t("Not saved on this device"), .warning);
    } else if (self.saved_notice) {
        design.statusChip(c, sys, sys.t("Saved"), .success);
    }
    if (ui.button(c, sys.t("Close"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed and action == .none) action = .close;
    dialog.end();
    if (dialog.closed or self.tab != .notifications) self.room_mode.close(c);
    if (self.viewRoomMode(c, sys, e2ee.rooms, dialog.backdrop.index)) |asked| action = asked;
    if (dialog.closed or self.tab != .appearance) self.asks_reset = false;
    if (self.asks_reset) {
        ui.access.hide(c, dialog.backdrop.index);
        self.viewReset(c, sys, preset, custom);
    }
    return action;
}

fn viewPage(
    self: *Settings,
    c: *ui.Context,
    sys: design.System,
    preset: *usize,
    custom: *design.ThemeCustomization,
    user_id: []const u8,
    is_preview: bool,
    e2ee: E2EEState,
    compact: bool,
) Action {
    const tk = sys.tokens;
    const env: SettingsItems.Env = .{ .settings = self, .custom = custom, .compact = compact };
    var action: Action = .none;
    switch (self.tab) {
        .appearance => self.viewAppearance(c, sys, env, preset),
        .account => {
            action = viewAccount(c, sys, user_id, is_preview, e2ee, .none);
        },
        .encryption => {
            action = viewEncryption(c, sys, user_id, is_preview, e2ee, .none);
        },
        .devices => {
            const asked = self.devices.view(c, sys, .{
                .status = e2ee.status,
                .is_preview = is_preview,
                .is_offline = if (e2ee.worker) |worker| worker.offline else true,
                .devices = e2ee.devices,
                .device_id = e2ee.device_id,
                .setup = e2ee.setup,
                .now_ms = e2ee.now_ms,
                .management = e2ee.management,
                .can_link = e2ee.can_link,
                .failure = e2ee.devices_failure,
            });
            if (asked != .none) action = .{ .devices = asked };
        },
        .notifications => {
            self.viewNotifications(c, sys, env, e2ee.rooms);
        },
        .calls => {
            CallSettings.view(c, sys, &self.calls, e2ee.calls);
            viewCard(c, sys, env, .calls, sys.t("Calls"), &.{ "Open voice rooms in call view instead of chat", "Start video calls with the camera off", "Ring for incoming calls", "Always use a relay" });
        },
        .accessibility => viewCard(c, sys, env, .accessibility, null, &.{ "High contrast borders", "Reduce motion", "Right-to-left (RTL) layout" }),
        .shortcuts => viewShortcuts(c, sys, env),
        .privacy => {
            viewCard(c, sys, env, .privacy, null, &.{ "Send read receipts", "Show typing indicators", "Link previews", "Link previews in encrypted rooms" });
            if (viewIgnored(c, sys, e2ee.worker, is_preview)) |user| action = .{ .unignore = user };
        },
        .chat => {
            viewCard(c, sys, env, .chat, sys.t("Writing"), &.{ "Enter sends the message", "Check spelling" });
            viewCard(c, sys, env, .chat, sys.t("Messages"), &.{ "Show avatars", "Group messages of the same author", "Format Markdown", "Show actions under the pointer" });
            viewCard(c, sys, env, .chat, sys.t("Pictures"), &.{ "Load pictures automatically", "Largest size" });
            viewCard(c, sys, env, .chat, sys.t("Time"), &.{ "Clock", "Time zone" });
            Sections.settings(c, sys, &self.sections);
        },
        .connection => if (ConnectionStates.view(c, sys, e2ee.connection)) {
            action = .retry_connection;
        },
        .feedback => self.feedback.view(c, sys),
        .packs => if (e2ee.packs) |packs|
            packs.view(c, sys, .{ .io = e2ee.io.?, .worker = e2ee.worker.?, .packs = e2ee.worker.?.rooms.packs })
        else
            ui.text(c, sys.t("Sign in to make a pack of your own."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true }),
    }
    return action;
}

/// Settings that are drawn from `SettingsItems`.
fn viewCard(c: *ui.Context, sys: design.System, env: SettingsItems.Env, comptime tab: Tab, title: ?[]const u8, comptime names: []const []const u8) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    if (title) |text| ui.text(c, text, .{ .size = sys.size(.title), .weight = .semibold });
    inline for (names) |name| viewItem(c, sys, env, SettingsItems.get(tab, name));
}

fn viewItem(c: *ui.Context, sys: design.System, env: SettingsItems.Env, item: *const SettingsItems.Item) void {
    if (!item.isSimple(env)) return;
    _ = sys.anchor(c, item.title.source);
    const title = sys.locale.of(item.title);
    const is_changed = switch (item.control) {
        .page, .link => unreachable,
        .toggle => |value| design.toggle(c, sys, title, value(env)),
        .choice => |values| chooseOne(c, sys, title, values.names, values.value, env),
        .draw => |draw| {
            draw(env, c, sys);
            return;
        },
        .keys => |keys| {
            const row = ui.div(c).row().wFull().itemsCenter().gap(10).py(4);
            defer row.end();
            const words = ui.div(c).column().w(0).grow();
            ui.text(c, title, .{ .size = sys.size(.body), .color = sys.theme.text, .wrap = true });
            words.end();
            design.kbdTag(c, sys, keys(sys));
            return;
        },
    };
    if (is_changed) {
        if (item.tab == .appearance) env.settings.saved_notice = true;
        c.changed = true;
    }
    if (item.control != .toggle) return;
    if (item.hint) |text| hint(c, sys, text(env, c, sys)) else if (item.about) |about| hint(c, sys, sys.locale.of(about));
}

/// One of a few values. True once another one is chosen.
fn chooseOne(c: *ui.Context, sys: design.System, label: []const u8, names: []const []const u8, value: *const fn (SettingsItems.Env, ?usize) usize, env: SettingsItems.Env) bool {
    const row = if (env.compact) ui.div(c).column().wFull().gap(6) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
    defer row.end();
    ui.text(c, label, .{ .size = sys.size(.body), .color = sys.theme.text });
    var buffer: [SettingsItems.max_names][]const u8 = undefined;
    const shown = buffer[0..names.len];
    for (shown, names) |*to, name| to.* = sys.tr(name);
    ui.key(c, label);
    var index = value(env, null);
    if (!design.segmented(c, sys, shown, &index)) return false;
    _ = value(env, index);
    return true;
}

fn openTab(self: *Settings, c: *ui.Context, tab: Tab, found: ?*const SettingsItems.Item) void {
    self.tab = tab;
    self.saved_notice = false;
    self.query.set("");
    self.reveal = found;
    self.waiting = null;
    c.changed = true;
}

/// The user sees this page: neither closed nor behind the results of a search.
pub fn shows(self: *const Settings, tab: Tab) bool {
    return self.is_open and self.tab == tab and self.term().len == 0;
}

fn term(self: *const Settings) []const u8 {
    return std.mem.trim(u8, self.query.text(), " \t");
}

/// Enter opens the first result.
fn viewSearch(self: *Settings, c: *ui.Context, sys: design.System) void {
    ui.key(c, "set-search");
    const box = ui.div(c).wFull();
    defer box.end();
    if (!ui.textField(c, &self.query, .{ .label = sys.t("Search settings"), .placeholder = sys.t("Search…"), .width = .fill, .size = sys.control }).submitted) return;
    const results: SettingsItems.Results = .of(sys, self.term());
    if (results.len > 0) self.openTab(c, results.found[0].tab, results.found[0]);
}

/// What can be changed at once shows here as on its page. The name of the page leads to it.
fn viewResults(c: *ui.Context, sys: design.System, env: SettingsItems.Env) void {
    const list = ui.div(c).column().wFull().gap(8);
    defer list.end();
    const results: SettingsItems.Results = .of(sys, env.settings.term());
    if (results.len == 0) hint(c, sys, sys.t("No matches"));
    var chosen: ?*const SettingsItems.Item = null;
    for (results.slice()) |item| {
        ui.key(c, c.print("found:{t}:{t}:{s}", .{ item.control, item.tab, item.title.source }));
        const card = design.sectionCard(c, sys);
        defer card.end();
        const is_simple = item.isSimple(env);
        if (viewWay(c, sys, item, is_simple)) chosen = item;
        if (is_simple) viewItem(c, sys, env, item);
    }
    if (chosen) |item| env.settings.openTab(c, item.tab, item);
}

/// The way to the page of a result, with its title unless that follows.
fn viewWay(c: *ui.Context, sys: design.System, item: *const SettingsItems.Item, is_simple: bool) bool {
    const tk = sys.tokens;
    const title = sys.locale.of(item.title);
    const page = sys.tr(item.tab.shortLabel());
    const row = ui.div(c).row().wFull().py(5).gap(10).itemsCenter().rounded(sys.radius_sm).hover(tk.surface_high).control();
    defer row.end();
    design.icon(c, item.tab.iconKind(), 15, tk.on_surface_variant);
    const words = ui.div(c).column().grow().minW(0).gap(2);
    defer words.end();
    if (!is_simple) ui.text(c, title, .{ .size = sys.size(.body), .weight = .medium, .wrap = true });
    if (is_simple or item.control != .page) ui.text(c, page, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    ui.access.describe(c, row.index, .{ .role = .button, .label = if (item.control == .page) sys.fmt(c, "Settings / {s}", .{title}) else c.print("{s}, {s}", .{ title, page }) });
    return c.interact(row.index, .{ .focusable = true }).clicked;
}

/// Scrolls to the chosen result. Until its page shows it, to what it stands under or to the top: for
/// some seconds, unless the user scrolls meanwhile.
fn scrollTo(self: *Settings, c: *ui.Context, scroll: ui.Div, target: design.Target) void {
    // The page is new, so nothing says yet where its parts are.
    if (c.rects.get(scroll.id()) == null) return c.frameIn(0);
    if (target.node != null) {
        const offset = offsetOf(c, scroll, target.node) orelse return c.frameIn(0);
        self.reveal = null;
        ui.setScrollOffset(c, scroll.id(), .y, offset);
        return c.frameIn(0);
    }
    if (self.waiting) |*waiting| {
        const now = ui.scrollOffset(c, scroll.id(), .y);
        if (waiting.offset == null) waiting.offset = now;
        if (waiting.offset != now or c.time - waiting.since > 10) self.reveal = null;
        return;
    }
    ui.setScrollOffset(c, scroll.id(), .y, offsetOf(c, scroll, target.beside) orelse 0);
    c.frameIn(0);
    // A page as a whole has nothing to wait for.
    if (target.title.len == 0) self.reveal = null else self.waiting = .{ .since = c.time };
}

/// Where to scroll for this node. Null before it was laid out.
fn offsetOf(c: *ui.Context, scroll: ui.Div, node: ?u32) ?f32 {
    const index = node orelse return null;
    if (index >= c.nodes.items.len) return null;
    const rect = c.rects.get(c.node(index).id) orelse return null;
    return @max(0, ui.scrollOffset(c, scroll.id(), .y) + rect.y - c.rects.get(scroll.id()).?.y - 24);
}

/// The question before the look is as it was at first, over the dialog.
fn viewReset(self: *Settings, c: *ui.Context, sys: design.System, preset: *usize, custom: *design.ThemeCustomization) void {
    var question = Dialog.begin(c, sys, .{ .key = "reset-appearance", .title = sys.t("Reset the appearance?") });
    defer question.end();
    ui.text(c, sys.t("The theme, its colors, the spacing, the corners, the room list and the text size go back to how they were at first."), .{ .size = sys.size(.body), .wrap = true });
    ui.text(c, sys.t("Your saved themes, the language and all other settings stay."), .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
    question.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) question.closed = true;
    if (ui.button(c, sys.t("Reset"), .{ .variant = .danger, .size = sys.size(.body), .focusable = true }).clicked) {
        preset.* = 0;
        custom.resetAppearance();
        self.compact_sidebar = false;
        self.sidebars = .{};
        self.part = null;
        self.saved_notice = true;
        question.closed = true;
    }
    if (question.closed) {
        self.asks_reset = false;
        c.changed = true;
    }
}

/// The menu of the room whose button is open, over the dialog.
fn viewRoomMode(self: *Settings, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, under: u32) ?Action {
    if (self.room_mode.at == null) return null;
    const room = for (rooms) |room| {
        if (room.notify_mode != null and self.room_mode.isOpenFor(room.id)) break room;
    } else {
        self.room_mode.close(c);
        return null;
    };
    const modes = std.enums.values(PushRules.Mode);
    var entries: [modes.len]design.MenuEntry = undefined;
    for (&entries, modes) |*entry, mode| {
        const is_current = mode == room.notify_mode.?;
        entry.* = .{ .label = Notifications.modeLabel(sys, mode), .icon = if (is_current) .check_circle else null, .is_current = is_current };
    }
    ui.access.hide(c, under);
    const mode = modes[self.room_mode.view(c, sys, design.clip(room.title), &entries) orelse return null];
    return if (mode == room.notify_mode.?) null else .{ .set_room_notifications = .{ .room_id = room.id, .mode = mode } };
}

fn viewAppearance(self: *Settings, c: *ui.Context, sys: design.System, env: SettingsItems.Env, preset: *usize) void {
    const tk = sys.tokens;
    const custom = env.custom;
    const compact = env.compact;

    self.viewThemes(c, sys, preset, custom, compact);

    design.hLine(c, tk.outline_variant);

    // The colors, and beside them what they do.
    {
        const both = if (compact) ui.div(c).column().wFull().gap(16) else ui.div(c).row().wFull().gap(16);
        defer both.end();
        self.viewColors(c, sys, preset.*, custom);
        viewSample(c, sys, custom);
    }

    design.hLine(c, tk.outline_variant);

    // Accent override swatches
    {
        const sec = ui.div(c).column().wFull().gap(8);
        _ = sys.anchor(c, "Ready-made accents");
        ui.text(c, sys.t("Ready-made accents"), .{ .size = sys.size(.message), .weight = .semibold });
        const row = ui.div(c).row().wFull().gap(8).wrapRows(6);
        var mine = paletteOf(preset.*, custom.*);
        const color = &mine.colors[@backingInt(Palette.Part.accent)];
        var is_own = true;
        for (design.accent_swatches, 0..) |sw, idx| {
            ui.key(c, c.print("accent:{d}", .{idx}));
            const own = Palette.toHex(sw.color orelse design.presets[preset.*].theme.accent);
            const accent = @backingInt(Palette.Part.accent);
            const active = if (custom.palette) |palette| palette.colors[accent] == own else custom.accent_swatch == idx;
            if (active) is_own = false;
            const chip = ui.div(c).row().px(10).py(6).gap(6).itemsCenter().rounded(sys.radius).bg(if (active) tk.surface_high else tk.surface_low).border(if (active) tk.outline else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
            const dot_color = sw.color orelse design.presets[preset.*].theme.accent;
            if (active) design.icon(c, .check_circle, 12, sys.theme.text);
            ui.div(c).size(12, 12).roundedFull().bg(dot_color).border(tk.outline_variant).borderW(1).end();
            ui.text(c, sys.tr(sw.name), .{ .size = sys.size(.label), .weight = if (active) .semibold else .medium });
            chip.end();
            ui.access.describe(c, chip.index, .{ .role = .button, .label = sys.tr(sw.name), .selected = active });
            if (c.interact(chip.index, .{ .focusable = true }).clicked) {
                if (custom.palette) |*palette| {
                    palette.colors[accent] = own;
                    self.part = null;
                } else {
                    custom.accent_swatch = idx;
                    self.part = null;
                }
                self.saved_notice = true;
                c.changed = true;
            }
        }
        if (OwnColor.chip(c, sys, if (is_own) color.* else null, self.picks_accent)) {
            self.picks_accent = !self.picks_accent;
            self.part = null;
        }
        row.end();
        if (self.picks_accent and OwnColor.view(c, sys, &self.picker, color)) self.usePalette(c, custom, mine);
        sec.end();
    }

    design.hLine(c, tk.outline_variant);

    viewCard(c, sys, env, .appearance, null, &.{ "Spacing", "Corner radius" });
    viewCard(c, sys, env, .appearance, null, &.{"Compact room list"});
    viewCard(c, sys, env, .appearance, null, &.{"Text size"});
    viewCard(c, sys, env, .appearance, null, &.{"Language"});
}

/// The presets, and the themes that the user saved.
fn viewThemes(self: *Settings, c: *ui.Context, sys: design.System, preset: *usize, custom: *design.ThemeCustomization, compact: bool) void {
    const tk = sys.tokens;
    const sec = ui.div(c).column().wFull().gap(10);
    defer sec.end();
    {
        const hdr = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(6);
        defer hdr.end();
        _ = sys.anchor(c, "Theme");
        ui.text(c, sys.t("Theme"), .{ .size = sys.size(.title), .weight = .semibold });
        if (custom.isCustom()) design.statusChip(c, sys, sys.t("Custom"), .info);
        ui.spacer(c);
        _ = sys.anchor(c, "Save theme");
        if (ui.button(c, sys.t("Save theme"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) self.openForm(.save);
        _ = sys.anchor(c, "Import theme");
        if (ui.button(c, sys.t("Import theme"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) self.openForm(.import);
    }
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(6);
        defer row.end();
        ui.text(c, sys.t("Mono and Cobalt are dark, Paper is light."), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        ui.spacer(c);
        // Paper while the system is light, and Mono while it is dark.
        _ = sys.anchor(c, "Follow the system");
        if (design.toggle(c, sys, sys.t("Follow the system"), &custom.follow_system_theme)) {
            if (custom.follow_system_theme) custom.palette = null;
            self.part = null;
            self.saved_notice = true;
            c.changed = true;
        }
    }

    if (self.theme_form != .none) self.viewThemeForm(c, sys, preset.*, custom);
    if (self.theme_notice.len > 0) ui.text(c, sys.tr(self.theme_notice), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });

    const grid = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().gap(10);
    const descs = [_][]const u8{ sys.t("Dark gray"), sys.t("Warm and light"), sys.t("Dark blue") };
    for (design.presets, 0..) |p, idx| {
        ui.key(c, c.print("preset:{d}", .{idx}));
        const selected = custom.palette == null and preset.* == idx;
        const box = ui.div(c).column();
        const card = (if (compact) box.wFull() else box.w(0).grow()).p(12).gap(6).rounded(sys.radius).bg(if (selected) tk.surface_high else tk.surface_low).border(if (selected) tk.outline else tk.outline_variant).borderW(1).hover(tk.surface_high).control();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, p.name, .{ .size = sys.size(.body), .weight = .semibold, .color = sys.theme.text });
        {
            const end = ui.div(c).row().itemsCenter().gap(8);
            defer end.end();
            if (selected) design.icon(c, .check_circle, 14, sys.theme.text);
            dots(c, p.palette());
        }
        top.end();
        ui.text(c, descs[idx], .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        card.end();
        ui.access.describe(c, card.index, .{ .role = .button, .label = p.name, .selected = selected });
        if (c.interact(card.index, .{ .focusable = true }).clicked) {
            preset.* = idx;
            custom.palette = null;
            custom.follow_system_theme = false;
            self.part = null;
            self.saved_notice = true;
            c.changed = true;
        }
    }
    grid.end();

    if (self.themes.len == 0) return;
    ui.text(c, sys.t("Saved themes"), .{ .size = sys.size(.body), .weight = .semibold });
    const list = ui.div(c).row().wFull().gap(8).wrapRows(8);
    defer list.end();
    var gone: ?usize = null;
    for (self.themes.slice(), 0..) |*theme, idx| {
        ui.key(c, c.print("theme:{s}", .{theme.title()}));
        const selected = std.meta.eql(custom.palette, theme.palette);
        const chip = ui.div(c).row().px(6).py(4).gap(4).itemsCenter().rounded(sys.radius).bg(if (selected) tk.surface_high else tk.surface_low).border(if (selected) tk.outline else tk.outline_variant).borderW(1);
        defer chip.end();
        const name = c.print("{s}", .{theme.title()});
        const pick = ui.div(c).row().px(4).py(3).gap(8).itemsCenter().rounded(sys.radius_sm).hover(tk.surface_high).control();
        if (selected) design.icon(c, .check_circle, 14, sys.theme.text);
        dots(c, theme.palette);
        const title = ui.div(c).maxW(200);
        ui.text(c, name, .{ .size = sys.size(.label), .weight = if (selected) .semibold else .medium, .truncate = .ellipsis });
        title.end();
        pick.end();
        ui.access.describe(c, pick.index, .{ .role = .button, .label = name, .selected = selected });
        if (c.interact(pick.index, .{ .focusable = true }).clicked) {
            custom.palette = theme.palette;
            custom.accent_swatch = 0;
            self.part = null;
            self.saved_notice = true;
            c.changed = true;
        }
        if (design.iconButton(c, "theme-share", .copy, false, sys, sys.fmt(c, "Copy {s} to share it", .{name}))) {
            c.clipboard.write(c.clipboard.ctx, c.print("{f}", .{theme.*}));
            self.theme_notice = sys.t("Copied. Others can paste it under Import theme.");
            c.changed = true;
        }
        if (design.iconButton(c, "theme-delete", .close, false, sys, sys.fmt(c, "Delete {s}", .{name}))) gone = idx;
    }
    if (gone) |idx| {
        self.themes.remove(idx);
        c.changed = true;
    }
}

fn dots(c: *ui.Context, palette: Palette) void {
    const row = ui.div(c).row().gap(3);
    defer row.end();
    for ([_]Palette.Part{ .background, .card, .accent }) |part| {
        ui.div(c).size(12, 12).roundedFull().bg(palette.get(part)).border(palette.get(.muted)).borderW(1).end();
    }
}

fn openForm(self: *Settings, form: @FieldType(Settings, "theme_form")) void {
    self.theme_form = if (self.theme_form == form) .none else form;
    self.theme_input.set("");
    self.theme_notice = "";
}

fn viewThemeForm(self: *Settings, c: *ui.Context, sys: design.System, preset: usize, custom: *design.ThemeCustomization) void {
    const saves = self.theme_form == .save;
    ui.key(c, c.print("theme-form:{t}", .{self.theme_form}));
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    const entered = ui.textField(c, &self.theme_input, .{ .placeholder = if (saves) sys.t("Name of the theme") else sys.t("Paste a theme: Name #0B100E …"), .width = .fill, .size = sys.size(.label) }).submitted;
    const clicked = ui.button(c, if (saves) sys.t("Save") else sys.t("Import"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked;
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) return self.openForm(.none);
    if (!entered and !clicked) return;
    c.changed = true;
    const theme = if (saves) Palette.Named.init(self.theme_input.text(), paletteOf(preset, custom.*)) else Palette.Named.parse(self.theme_input.text());
    if (theme) |t| if (self.themes.put(t)) {
        custom.palette = t.palette;
        custom.accent_swatch = 0;
        self.part = null;
        self.openForm(.none);
        self.saved_notice = true;
        return;
    };
    self.theme_notice = if (theme != null) i18n.mark("There is no room for more themes. Delete one first.") else if (saves) i18n.mark("Enter a name of up to 40 letters, without #.") else i18n.mark("This is not a theme. It has a name and seven colors.");
}

/// The colors in use, without what high contrast makes of them.
fn paletteOf(preset: usize, custom: design.ThemeCustomization) Palette {
    return custom.palette orelse design.presets[preset].withCustomization(.{ .accent_swatch = custom.accent_swatch }).palette();
}

fn viewColors(self: *Settings, c: *ui.Context, sys: design.System, preset: usize, custom: *design.ThemeCustomization) void {
    const tk = sys.tokens;
    const col = ui.div(c).column().wFull().gap(6);
    defer col.end();
    _ = sys.anchor(c, "Colors");
    ui.text(c, sys.t("Colors"), .{ .size = sys.size(.message), .weight = .semibold });
    var palette = paletteOf(preset, custom.*);
    const before = palette;
    for (std.enums.values(Palette.Part)) |part| {
        const color = &palette.colors[@backingInt(part)];
        const is_open = self.part == part;
        ui.key(c, c.print("color:{t}", .{part}));
        const box = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(if (is_open) tk.outline else tk.outline_variant).borderW(1);
        defer box.end();
        const row = ui.div(c).row().wFull().px(10).py(7).gap(8).itemsCenter().rounded(sys.radius).hover(tk.surface_high).control();
        const words = ui.div(c).row().grow().minW(0);
        ui.text(c, sys.tr(part.label()), .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
        words.end();
        const digits = c.print("#{X:0>6}", .{color.*});
        ui.text(c, digits, .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        ui.div(c).size(18, 18).rounded(sys.radius_sm).bg(.hex(color.*)).border(tk.outline).borderW(1).end();
        row.end();
        ui.access.describe(c, row.index, .{ .role = .button, .label = c.print("{s}, {s}", .{ sys.tr(part.label()), digits }), .selected = is_open });
        if (c.interact(row.index, .{ .focusable = true }).clicked) {
            self.part = if (is_open) null else part;
            self.picks_accent = false;
            c.changed = true;
        }
        if (!is_open) continue;
        const edit = ui.div(c).column().wFull().px(10).pt(6).pb(10).gap(4);
        defer edit.end();
        _ = OwnColor.view(c, sys, &self.picker, color);
    }
    if (!palette.isReadable()) ui.text(c, sys.t("Some text will be hard to read with these colors."), .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
    if (!palette.showsAccent()) ui.text(c, sys.t("The accent is hard to see on these backgrounds."), .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
    if (!std.meta.eql(palette, before)) self.usePalette(c, custom, palette);
}

fn usePalette(self: *Settings, c: *ui.Context, custom: *design.ThemeCustomization, palette: Palette) void {
    custom.palette = palette;
    custom.accent_swatch = 0;
    self.saved_notice = true;
    c.changed = true;
}

fn viewSample(c: *ui.Context, sys: design.System, custom: *const design.ThemeCustomization) void {
    const tk = sys.tokens;
    {
        const wrap = ui.div(c).column().wFull().gap(6);
        ui.text(c, sys.t("Live preview"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
        const preview = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
        const ph = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(6).bg(tk.surface_lowest);
        design.icon(c, .tag, 13, tk.on_surface_variant);
        ui.text(c, "general", .{ .size = sys.size(.label), .weight = .semibold });
        ui.spacer(c);
        ui.text(c, sys.t("14 online"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        ph.end();
        design.hLine(c, tk.outline_variant);
        const pm = ui.div(c).column().wFull().p(12).gap(custom.density.messageGap()).bg(sys.theme.background);
        previewMsg(c, sys, "M", "Morgan", "14:08", "The timeline keeps its place now.");
        {
            const div = ui.div(c).row().wFull().itemsCenter().gap(8);
            ui.div(c).grow().h(1).bg(tk.mention).end();
            ui.text(c, sys.t("NEW"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.mention });
            ui.div(c).grow().h(1).bg(tk.mention).end();
            div.end();
        }
        previewMsg(c, sys, "A", "Alex", "14:21", "I will try Paper in daylight.");
        pm.end();
        design.hLine(c, tk.outline_variant);
        {
            const pc = ui.div(c).row().wFull().px(12).py(8).itemsCenter().justifyBetween().gap(8).bg(tk.surface);
            ui.text(c, sys.t("Message #general…"), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
            design.badge(c, sys, sys.t("Send"), sys.theme.accent, sys.theme.accent_text, null);
            pc.end();
        }
        preview.end();
        wrap.end();
    }
}

fn previewMsg(c: *ui.Context, sys: design.System, initials: []const u8, author: []const u8, ts: []const u8, body: []const u8) void {
    const tk = sys.tokens;
    const row = ui.div(c).row().wFull().gap(10);
    const av = ui.div(c).size(26, 26).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
    ui.text(c, initials, .{ .size = 10, .weight = .bold });
    av.end();
    const col = ui.div(c).column().grow().gap(2);
    const meta = ui.div(c).row().gap(6).itemsCenter();
    ui.text(c, author, .{ .size = sys.size(.label), .weight = .semibold });
    ui.text(c, ts, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    meta.end();
    ui.text(c, body, .{ .size = sys.size(.body), .wrap = true });
    col.end();
    row.end();
}

fn viewAccount(
    c: *ui.Context,
    sys: design.System,
    user_id: []const u8,
    is_preview: bool,
    e2ee: E2EEState,
    existing: Action,
) Action {
    const tk = sys.tokens;
    var action = existing;

    const card = design.sectionCard(c, sys);
    if (e2ee.profile) |profile| {
        profile.view(c, sys, e2ee.worker.?, e2ee.avatars.?, user_id);
    } else {
        const row = ui.div(c).row().wFull().itemsCenter().gap(14);
        const av = ui.div(c).size(48, 48).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        design.icon(c, .users, 20, sys.theme.text);
        av.end();
        const info = ui.div(c).column().grow().gap(3);
        ui.text(c, user_id, .{ .size = sys.size(.title), .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, if (is_preview) sys.t("Offline UI preview account") else sys.t("Signed-in Matrix account"), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
        info.end();
        row.end();
    }
    card.end();
    if (e2ee.presence) |presence| {
        presence.view(c, sys, e2ee.worker.?, user_id);
        const asked = AccountSecurity.cards(c, sys, e2ee.management, e2ee.contacts.?, e2ee.worker.?.offline);
        if (asked != .none) action = .{ .account = asked };
    }

    const out_card = design.sectionCard(c, sys);
    const out_row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
    const out_col = ui.div(c).column().grow().gap(2);
    _ = sys.anchor(c, "Sign out of Zatrix");
    ui.text(c, if (is_preview) sys.t("Exit preview session") else sys.t("Sign out of Zatrix"), .{ .size = sys.size(.body), .weight = .semibold });
    const blocked = if (e2ee.setup) |setup| setup.blocksSignOut() else false;
    ui.text(c, if (blocked) sys.t("Wait until the key backup is set up.") else if (is_preview) sys.t("Return to the sign-in screen.") else sys.t("Rooms stay stored on this device, without encryption, after you sign out."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    out_col.end();
    if (ui.button(c, if (is_preview) sys.t("Exit preview") else sys.t("Sign out"), .{ .variant = .danger, .size = sys.size(.label), .focusable = true, .disabled = blocked }).clicked) {
        action = .sign_out;
    }
    out_row.end();
    out_card.end();

    return action;
}

fn viewEncryption(
    c: *ui.Context,
    sys: design.System,
    user_id: []const u8,
    is_preview: bool,
    e2ee: E2EEState,
    existing: Action,
) Action {
    const tk = sys.tokens;
    var action = existing;
    const sec_card = design.sectionCard(c, sys);
    const sec_hdr = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
    ui.text(c, sys.t("Encryption"), .{ .size = sys.size(.message), .weight = .semibold });
    const chip: struct { []const u8, design.Tone } = if (is_preview)
        .{ sys.t("Preview"), .neutral }
    else switch (e2ee.status) {
        .ready => .{ sys.t("Ready"), .success },
        .closed => .{ sys.t("Opening"), .info },
        .locked => .{ sys.t("Keyring locked"), .warning },
        .failed => .{ sys.t("Cannot be opened"), .danger },
        .disabled => .{ sys.t("Not in this build"), .warning },
    };
    design.statusChip(c, sys, chip[0], chip[1]);
    sec_hdr.end();

    if (is_preview) {
        ui.text(c, sys.t("Sign in to verify devices and recover encrypted messages."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    } else if (e2ee.status == .disabled) {
        ui.text(c, sys.t("This copy of Zatrix has no encryption: no encrypted rooms, device verification or key backup."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    } else if (e2ee.status == .locked or e2ee.status == .failed) {
        ui.text(c, sys.t("Unlock the system keyring and try again to open the keys of this device."), .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
        if (ui.button(c, sys.t("Retry unlock"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked) {
            action = .retry_crypto;
        }
    } else if (e2ee.status == .ready) {
        if (e2ee.setup) |setup| setup.view(c, sys, e2ee.worker.?, user_id);
    }
    sec_card.end();
    return action;
}

fn viewNotifications(self: *Settings, c: *ui.Context, sys: design.System, env: SettingsItems.Env, rooms: []const Inbox.Room) void {
    const tk = sys.tokens;
    system: {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const muted = tk.on_surface_variant;
        if (self.system_notifications == .unavailable) {
            ui.text(c, sys.t("Not available on this system yet"), .{ .size = sys.size(.label), .color = muted, .wrap = true });
            // The modes below are push rules of the account and apply to its other devices too.
            break :system;
        }
        if (self.system_notifications == .failing) {
            ui.text(c, sys.t("The last notification could not be shown. The system may not allow it."), .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
        }
        viewItem(c, sys, env, SettingsItems.get(.notifications, "Desktop notifications"));
        viewItem(c, sys, env, SettingsItems.get(.notifications, "Notification sounds"));
        design.hLine(c, tk.outline_variant);
        ui.text(c, sys.t("What a notification shows"), .{ .size = sys.size(.body), .weight = .medium });
        viewItem(c, sys, env, SettingsItems.get(.notifications, "Show sender name"));
        viewItem(c, sys, env, SettingsItems.get(.notifications, "Show message preview"));

        // An example of what a notification shows
        {
            const preview = ui.div(c).row().wFull().p(12).gap(12).itemsCenter().justifyBetween().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const left = ui.div(c).row().grow().itemsCenter().gap(10);
            const badge = ui.div(c).size(30, 30).rounded(sys.radius).bg(sys.theme.accent).center();
            ui.text(c, "Z", .{ .size = sys.size(.label), .weight = .bold, .color = sys.theme.accent_text });
            badge.end();
            const text_col = ui.div(c).column().grow().gap(2);
            const prev_title: []const u8 = if (self.notification_mode == 0) "Zatrix" else "Morgan (Design)";
            const prev_body: []const u8 = switch (self.notification_mode) {
                2 => "The new plan is ready.",
                else => sys.t("New message"),
            };
            ui.text(c, prev_title, .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
            ui.text(c, prev_body, .{ .size = sys.size(.label), .color = muted, .wrap = true });
            text_col.end();
            left.end();
            ui.text(c, sys.t("Live preview"), .{ .size = sys.size(.caption), .color = muted });
            preview.end();
        }
    }

    var has_modes = false;
    for (rooms) |r| if (r.notify_mode != null) {
        has_modes = true;
        break;
    };
    if (has_modes) {
        const sec = ui.div(c).column().wFull().gap(8);
        defer sec.end();
        _ = sys.anchor(c, "Rooms");
        ui.text(c, sys.t("Rooms"), .{ .size = sys.size(.title), .weight = .semibold });
        ui.text(c, sys.t("Choose for each room what notifies you."), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
        var shown: usize = 0;
        for (rooms) |room| {
            const current = room.notify_mode orelse continue;
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            ui.key(c, c.print("rmode:{s}", .{room.id}));
            const row = ui.div(c).row().wFull().px(14).py(8).itemsCenter().gap(10);
            const name = ui.div(c).row().grow().minW(0);
            ui.text(c, design.clip(room.title), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
            name.end();
            self.room_mode.button(c, sys, room.id, design.clip(room.title), Notifications.modeLabel(sys, current));
            row.end();
        }
        table.end();
    }
}

fn hint(c: *ui.Context, sys: design.System, text: []const u8) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
}

fn viewShortcuts(c: *ui.Context, sys: design.System, env: SettingsItems.Env) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    var is_first = true;
    for (&SettingsItems.items) |*item| if (item.control == .keys) {
        if (!is_first) design.hLine(c, sys.tokens.outline_variant);
        is_first = false;
        viewItem(c, sys, env, item);
    };
}

fn viewIgnored(c: *ui.Context, sys: design.System, worker: ?*Inbox.Worker, is_preview: bool) ?[]const u8 {
    const tk = sys.tokens;
    var chosen: ?[]const u8 = null;
    const card = design.sectionCard(c, sys);
    defer card.end();
    _ = sys.anchor(c, "Ignored users");
    ui.text(c, sys.t("Ignored users"), .{ .size = sys.size(.title), .weight = .semibold });
    hint(c, sys, sys.t("You do not see their messages and invites, on all your devices. They are not told. Click a name in a room to ignore someone."));
    const ignored = if (worker) |known| known.rooms.ignored else &.{};
    if (ignored.len == 0) {
        ui.text(c, sys.t("You ignore nobody."), .{ .size = sys.size(.body), .color = tk.on_surface_variant });
        return null;
    }
    for (ignored) |user| {
        ui.key(c, c.print("ignored:{s}", .{user}));
        const row = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer row.end();
        const known = design.knownPerson(c, worker.?.rooms.items, user);
        const face = ui.div(c).size(32, 32).rounded(sys.radius).bg(tk.surface_high).center();
        const has_picture = if (sys.pictures) |pictures| pictures.picture(c, face, known.avatar_url, 32, sys.radius) else false;
        if (!has_picture) ui.text(c, @import("../Workspace.zig").initial(known.name), .{ .size = 12, .weight = .bold });
        face.end();
        const name = ui.div(c).column().grow().minW(0).tooltip(design.clip(user), .{});
        ui.text(c, known.name, .{ .size = sys.size(.body), .weight = .medium, .wrap = true });
        name.end();
        const it = ui.button(c, sys.t("Unignore"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true, .disabled = is_preview });
        if (it.clicked) chosen = user;
    }
    hint(c, sys, sys.t("What someone wrote while you ignored them may stay missing."));
    return chosen;
}
