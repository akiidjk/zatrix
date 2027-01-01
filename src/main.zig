const std = @import("std");
const i18n = @import("i18n.zig");
const spellcheck = @import("spellcheck.zig");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("design.zig");
const Gallery = @import("Gallery.zig");
const shortcuts = @import("shortcuts.zig");
const rtl = @import("rtl.zig");
const Inbox = @import("Inbox.zig");
const Accounts = @import("Accounts.zig");
pub const Tray = @import("ui/Tray.zig").Tray(nanoui.App, nanoui.Tray);
pub const Notify = @import("notify.zig");
pub const SecretStore = @import("SecretStore.zig");
pub const session_mod = @import("session.zig");

pub const panic = nanoui.panic;
pub const std_options = nanoui.std_options;

fn hasLinuxSessionBus(vars: *const std.process.Environ.Map, io: std.Io) bool {
    if (builtin.os.tag != .linux) return false;
    if (vars.get("DBUS_SESSION_BUS_ADDRESS")) |addr| {
        if (addr.len > 0) return true;
    }
    if (vars.get("XDG_RUNTIME_DIR")) |dir| {
        if (dir.len > 0) {
            const path = std.fs.path.join(gpa, &.{ dir, "bus" }) catch return false;
            defer gpa.free(path);
            std.Io.Dir.cwd().access(io, path, .{}) catch return false;
            return true;
        }
    }
    return false;
}

pub fn main(init: nanoui.Init) !void {
    const args = if (nanoui.Init == std.process.Init) init.minimal.args else init.args;
    {
        // Before anything else: the helper has a sandbox to enter.
        var iter = try args.iterateAllocator(gpa);
        defer iter.deinit();
        _ = iter.next();
        if (iter.next()) |arg| {
            if (SoundHelper.Kind.ofFlag(arg)) |kind| SoundHelper.run(kind);
            if (std.mem.eql(u8, arg, "--version")) {
                const io = std.Io.Threaded.global_single_threaded.io();
                return std.Io.File.stdout().writeStreamingAll(io, "zatrix " ++ @import("build_options").version ++ "\n");
            }
        }
    }
    if (nanoui.Init == std.process.Init and @import("builtin").os.tag == .linux) {
        var iter = args.iterate();
        _ = iter.next();
        if (iter.next()) |arg| if (std.mem.eql(u8, arg, Picture.helper_flag)) return Picture.serve(gpa, init.io, iter.next() orelse return error.MissingArgument);
    }
    const env = if (nanoui.Init == std.process.Init) init.minimal.environ else init.environ;
    var vars = try env.createMap(gpa);
    defer vars.deinit();
    const known_root = vars.get("LOCALAPPDATA") orelse vars.get("XDG_DATA_HOME") orelse "";
    const fallback = if (known_root.len == 0) try std.fs.path.join(gpa, &.{ vars.get("HOME") orelse "", ".local", "share" }) else null;
    defer if (fallback) |path| gpa.free(path);
    const data_root = fallback orelse known_root;
    var is_preview = false;
    var shows_components = false;
    var forced_theme: ?usize = null;
    var link: DeepLink.Pending = .{};
    defer link.clear();
    var iter = try args.iterateAllocator(gpa);
    defer iter.deinit();
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--preview")) is_preview = true;
        if (std.mem.eql(u8, arg, "--paper")) forced_theme = 1;
        if (std.mem.eql(u8, arg, "--components")) shows_components = true;
        // NanoUI hands over only what has a `//`, and on macOS nothing of the command line.
        if (DeepLink.isLink(arg)) link.hold(arg);
    }
    // Before anything opens the data folder, also NanoUI. Samples open none, and neither does the app
    // where the path is not absolute.
    var instance: ?SingleInstance = null;
    if (!is_preview and !shows_components and std.fs.path.isAbsolute(data_root)) {
        const io = std.Io.Threaded.global_single_threaded.io();
        instance = SingleInstance.begin(io, data_root, link.get(), SingleInstance.default_patience) catch |err| switch (err) {
            error.NotAnswering => std.process.fatal("Zatrix is already running with this data folder, but does not answer. Quit it and try again.", .{}),
            else => std.process.fatal("Zatrix cannot lock its data folder, so it does not open it: {t}", .{err}),
        } orelse return;
    }
    // After all that uses the data folder.
    defer if (instance) |*held| held.end();
    app_id.announce();
    const app = try nanoui.App.create(init, .{ .name = "Zatrix" });
    defer app.destroy();
    var accounts: Accounts = .{ .io = app.io, .data_root = data_root };
    if (link.get()) |text| accounts.link.hold(text);
    const state = try accounts.addFirst();
    state.data_root = data_root;
    state.preview = is_preview;
    state.components = shows_components;
    state.forced_theme = forced_theme;
    app.options.ctx = &accounts;
    app.options.on_open_urls = Accounts.openUrls;
    app.options.on_settings = Accounts.askSettings;
    // The one that is there was made before anything answered Settings….
    if (builtin.os.tag == .macos) try app.setMenu(&nanoui.App.default_menu);
    state.is_dark = nanoui.isDark;
    var with_tray = false;
    if (!state.preview and !state.components) {
        state.system_locale = i18n.detectSystemLocale(&vars);
        var tag: [i18n.max_tag]u8 = undefined;
        state.workspace.spelling.setSystemTag(i18n.detectSystemTag(&vars, &tag));
        state.workspace.spelling.opener = spellcheck.system;
        const choices = state.preferences.load(app.io, state.data_root);
        state.gallery.preset = choices.theme;
        state.workspace.customization = choices.look;
        state.workspace.settings.choose(choices.app);
        const has_session_bus = hasLinuxSessionBus(&vars, app.io);
        state.secret_store = SecretStore.platform(has_session_bus, &accounts.data_root);
        Notify.events.listen(.{ .ctx = &accounts, .call = Accounts.wakeForNotification });
        state.workspace.worker.wake = .{ .ctx = &accounts, .func = Accounts.wake };
        state.workspace.notifications.adapter = Notify.platform(has_session_bus);
        if (NativeEngine.findHelper(app.io, gpa)) |path| {
            accounts.native = .{ .io = app.io, .path = path };
            state.workspace.calls.opener = .{ .ctx = &accounts.native, .open = NativeEngine.open };
            state.workspace.calls.wake = .{ .ctx = &accounts, .func = Accounts.wake };
        }
        with_tray = builtin.os.tag != .linux or has_session_bus;
    }
    state.workspace.settings.save_failed = state.preferences.unreadable;
    if (state.forced_theme) |theme| {
        state.gallery.preset = theme;
        state.workspace.customization.palette = null;
        state.workspace.customization.follow_system_theme = false;
    }
    // While what the slots borrow is still there.
    defer accounts.deinit();
    _ = try app.newWindow(.{
        .title = "Zatrix",
        .width = 1040,
        .height = 720,
        .content = .{ .view = accounts.uiView() },
    });
    var tray: Tray = .{ .app = app, .io = app.io, .setup = &state.workspace.setup };
    if (with_tray) tray.start();
    defer tray.stop();
    state.tray = &tray;
    if (instance) |*held| held.listen(.{ .ctx = &accounts, .call = Accounts.startedAgain }) catch |err|
        std.log.warn("A second start cannot reach this one: {t}", .{err});
    // While the accounts can still take a link.
    defer if (instance) |*held| held.silence();
    try app.run();
}

const matrix = @import("matrix");
const app_id = @import("app_id.zig");
const Picture = @import("Picture.zig");
const Preferences = @import("Preferences.zig");
const BrowserAuth = @import("client/BrowserAuth.zig");
const MessageText = @import("ui/MessageText.zig");
const QrClient = @import("client/QrLogin.zig");
const QrLogin = @import("ui/QrLogin.zig");
const DeepLink = @import("client/DeepLink.zig");
const SingleInstance = @import("SingleInstance.zig");
const SoundHelper = @import("SoundHelper.zig");
const NativeEngine = @import("calls/NativeEngine.zig");
const CallController = @import("calls/Controller.zig");
const auth = matrix.auth;
const gpa = std.heap.c_allocator;

const StoreState = enum {
    unknown,
    available,
    unavailable,
    read_failed,
};

const PendingKind = enum {
    none,
    restore,
    sign_in,
    browser,
    qr,
    register,
    logout,
    local_logout,
};

const Result = union(enum) {
    restored_unavailable,
    restored_empty,
    restored_store_error: []const u8,
    restored_invalid: []const u8,
    /// Not verified yet.
    restored: session_mod.Account,
    signed_in: struct {
        session: auth.Session,
        oauth: ?session_mod.OAuth,
        remembered: bool,
        warning: ?[]const u8 = null,
        /// From the device that approved a sign-in with a QR code.
        secrets: ?QrClient.OwnedSecrets = null,
    },
    /// The server has no password sign-in, or the user asked for the browser.
    offer: BrowserAuth.Offer,
    canceled,
    signed_out: struct { warning: ?[]const u8 = null },
    logout_failed: []const u8,
    failure: []const u8,
};

const Credentials = struct {
    server: []const u8,
    user: []const u8,
    password: []u8,
    token: []u8,
    registering: bool,
    remember: bool,
    store: SecretStore,

    fn deinit(self: Credentials) void {
        for ([_][]u8{ self.password, self.token }) |buf| {
            std.crypto.secureZero(u8, buf);
            gpa.free(buf);
        }
    }
};

const Request = union(enum) {
    /// The other saved accounts go to `others`.
    restore: struct { store: SecretStore, others: *session_mod.Accounts },
    authenticate: Credentials,
    browser: struct { server: []const u8, method: BrowserAuth.Method, handoff: *BrowserAuth.Handoff, remember: bool, store: SecretStore },
    qr: struct { start: QrClient.Start, progress: *QrClient.Progress, remember: bool, store: SecretStore },
    logout: struct { session: *auth.Session, oauth: ?session_mod.OAuth, store: SecretStore, remembered: bool },
    local_logout: struct { session: *const auth.Session, store: SecretStore, remembered: bool },

    fn run(req: Request, io: std.Io, done: *std.atomic.Value(bool)) Result {
        defer done.store(true, .release);
        var client = matrix.HttpClient.init(gpa, io);
        defer client.deinit();
        switch (req) {
            .restore => |r| return restoreSession(io, gpa, r.store, r.others),
            .authenticate => |fields| {
                defer fields.deinit();
                const result: BrowserAuth.Outcome = if (fields.registering) blk: {
                    const result = @import("registration.zig").create(&client, gpa, io, fields.server, fields.user, fields.password, fields.token) catch
                        return .{ .failure = i18n.mark("Could not complete registration.") };
                    break :blk switch (result) {
                        .success => |s| .{ .signed_in = .{ .session = s } },
                        .failure => |message| .{ .failure = message },
                    };
                } else signIn(&client, io, fields.server, fields.user, fields.password) catch
                    return .{ .failure = i18n.mark("Could not complete sign-in.") };
                return keep(result, io, fields.store, fields.remember);
            },
            .browser => |b| {
                const result = BrowserAuth.run(&client, io, gpa, b.server, b.method, b.handoff, BrowserAuth.default_timeout) catch |err|
                    return if (err == error.Canceled) .canceled else .{ .failure = i18n.mark("Could not complete sign-in.") };
                return keep(result, io, b.store, b.remember);
            },
            .qr => |b| {
                const outcome = QrClient.signIn(&client, io, b.start, b.progress, .{}) catch |err|
                    return if (err == error.Canceled) .canceled else .{ .failure = i18n.mark("Could not complete sign-in.") };
                const signed_in = switch (outcome) {
                    .signed_in => |signed_in| signed_in,
                    .failure => |message| return .{ .failure = message },
                };
                var result = keep(.{ .signed_in = .{ .session = signed_in.session, .oauth = signed_in.oauth } }, io, b.store, b.remember);
                result.signed_in.secrets = signed_in.secrets;
                if (signed_in.secrets == null and result.signed_in.warning == null)
                    result.signed_in.warning = i18n.mark("Signed in, but the other device did not send the keys of your messages. Verify this device to read them.");
                return result;
            },
            .logout => |ctx| {
                const outcome = session_mod.logout(&client, io, gpa, ctx.session, ctx.store, ctx.remembered, ctx.oauth) catch
                    return .{ .logout_failed = i18n.mark("Sign-out failed. Try again or sign out on this device.") };
                return switch (outcome) {
                    .logged_out => |info| .{ .signed_out = .{
                        .warning = if (info.clear_failed)
                            i18n.mark("Signed out, but could not remove saved credentials from the system keyring.")
                        else
                            null,
                    } },
                    .failed_transient => |info| .{ .logout_failed = if (info.save_failed)
                        i18n.mark("Sign-out failed and could not update the system keyring.")
                    else
                        i18n.mark("Sign-out failed. Try again or sign out on this device.") },
                };
            },
            .local_logout => |ctx| {
                if (ctx.remembered) {
                    session_mod.forget(ctx.store, io, gpa, ctx.session) catch {
                        return .{ .logout_failed = i18n.mark("Could not remove saved credentials from the system keyring. Try again.") };
                    };
                }
                return .{ .signed_out = .{
                    .warning = i18n.mark("Signed out on this device. Could not notify the server."),
                } };
            },
        }
    }

    fn keep(result: BrowserAuth.Outcome, io: std.Io, store: SecretStore, remember: bool) Result {
        const signed_in = switch (result) {
            .signed_in => |signed_in| signed_in,
            .offer => |offer| return .{ .offer = offer },
            .failure => |message| return .{ .failure = message },
        };
        const is_saved = if (remember) if (session_mod.save(store, io, gpa, &signed_in.session, signed_in.oauth)) |_| true else |_| false else false;
        return .{ .signed_in = .{
            .session = signed_in.session,
            .oauth = signed_in.oauth,
            .remembered = is_saved,
            .warning = if (remember and !is_saved)
                i18n.mark("Signed in, but could not save credentials to the system keyring. This session stays in memory only.")
            else
                null,
        } };
    }

    /// Asks no server, so that the rooms show at once. The worker of each account verifies it.
    fn restoreSession(io: std.Io, allocator: std.mem.Allocator, store: SecretStore, others: *session_mod.Accounts) Result {
        const restored = session_mod.restore(store, io, allocator) catch
            return .{ .restored_store_error = i18n.mark("Not enough memory to restore saved session. Sessions stay in memory.") };
        others.* = switch (restored) {
            .found => |accounts| accounts,
            .empty => return .restored_empty,
            .unavailable => return .restored_unavailable,
            .failed => return .{ .restored_store_error = i18n.mark("Could not read saved session from the system keyring. Sessions stay in memory.") },
            .damaged => return .{ .restored_invalid = session_mod.corrupt_session_message },
        };
        return .{ .restored = others.list.orderedRemove(0) };
    }

    fn signIn(client: *matrix.HttpClient, io: std.Io, server: []const u8, user: []const u8, password: []const u8) !BrowserAuth.Outcome {
        const deadline = matrix.HttpClient.default_timeout.toDeadline(io);
        const policy: auth.SchemePolicy = session_mod.scheme_policy;
        var flows = try auth.getLoginFlows(client, gpa, server, .{ .scheme_policy = policy, .timeout = deadline });
        defer flows.deinit(gpa);
        switch (flows) {
            .flows => |f| if (!f.supportsPassword()) {
                var metadata = try matrix.oauth.getAuthMetadata(client, gpa, server, .{ .scheme_policy = policy, .timeout = deadline });
                defer metadata.deinit(gpa);
                if (metadata == .metadata) return .{ .failure = i18n.mark("This server has no password sign-in. Continue in the browser.") };
                if (f.ssoFlow() == null) return .{ .failure = i18n.mark("This server does not offer password login.") };
                return .{ .offer = try .init(gpa, server, &flows) };
            },
            .failed => |err| return .{ .failure = BrowserAuth.flowsFailure(err) },
        }
        var result = try auth.login(client, gpa, server, .{
            .credentials = .{ .password = .{ .identifier = .{ .user = user }, .password = password } },
            .initial_device_display_name = "Zatrix",
            .refresh_token = true,
        }, .{ .scheme_policy = policy, .timeout = deadline });
        defer result.deinit(gpa);
        return switch (result) {
            .authenticated => |session| .{ .signed_in = .{ .session = try auth.Session.fromLogin(gpa, server, policy, session) } },
            .failed => |err| .{ .failure = if (err == .matrix_error and err.matrix_error.value.status == 403)
                i18n.mark("Sign-in rejected. Check your credentials.")
            else
                i18n.mark("Sign-in failed. Try again.") },
        };
    }
};

/// One account: its session and workspace, or the form to sign in to one. `Accounts` has several.
pub const State = struct {
    io: std.Io,
    /// Tells the accounts apart, also for the IDs of NanoUI. Zero without `Accounts`.
    serial: u32 = 0,
    /// The form adds an account to those that are signed in, so there is a way back to them.
    is_adding: bool = false,
    wants_back: bool = false,
    /// The session is new in this slot, so it takes the place of the slot that has the same device.
    is_new_login: bool = false,
    /// Saved accounts besides `session`, for `Accounts`. The restore job writes it.
    others: session_mod.Accounts = .{},
    /// What became of another account.
    farewell: ?struct { user_id: ?[]u8, text: []const u8 } = null,
    /// The user of the session that ended last.
    last_user: ?[]u8 = null,
    workspace: @import("Workspace.zig") = .{},
    secret_store: SecretStore = .unavailable,
    store_state: StoreState = .unknown,
    restore_checked: bool = false,
    remember: bool = false,
    remembered: bool = false,
    session_verified: bool = false,
    workspace_offline: bool = false,
    /// What the user chose others to see, while a sign-out runs that may fail.
    sync_presence: ?@import("Inbox.zig").Presence.State = null,
    logout_offline_failed: bool = false,
    preview: bool = false,
    data_root: []const u8 = "",
    preferences: Preferences = .{},
    /// Of the command line, for this run only unless the user picks another one.
    forced_theme: ?usize = null,
    gallery: Gallery = .{},
    components: bool = false,
    details: bool = false,
    server: ui.TextBuffer = .{},
    user: ui.TextBuffer = .{},
    registering: bool = false,
    token: ui.TextBuffer = .{},
    password: ui.TextBuffer = .{},
    show_password: bool = false,
    message: ?[]const u8 = null,
    session: ?auth.Session = null,
    /// Of `session`, if it began with OAuth 2.0.
    oauth: ?session_mod.OAuth = null,
    /// What the server that the form names has besides passwords, once it was asked.
    offer: ?BrowserAuth.Offer = null,
    handoff: BrowserAuth.Handoff = .{},
    browser: enum { waiting, opened, failed } = .waiting,
    /// The sign-in with a QR code, while its page takes the place of the form.
    qr: QrLogin = .{},
    is_qr: bool = false,
    /// Until the workspace takes them over.
    secrets: ?QrClient.OwnedSecrets = null,
    pending: ?std.Io.Future(Result) = null,
    pending_kind: PendingKind = .none,
    done: std.atomic.Value(bool) = .init(false),
    /// Null in tests.
    tray: ?*Tray = null,
    /// Signs out once the peer of a call knows, or at this time.
    leaving: ?struct { kind: PendingKind, until_ms: u64 } = null,
    /// English in tests and previews.
    system_locale: i18n.Locale = .en,
    os: shortcuts.Os = shortcuts.native,
    /// Whether the system is dark. Null in tests, where the theme then stays as it is.
    is_dark: ?*const fn () bool = null,
    /// The menu bar asks for the settings.
    wants_settings: bool = false,
    /// What had the keyboard in the last frame.
    focused: u64 = 0,
    text_menu: @import("ui/TextMenu.zig") = .{},

    pub fn uiView(self: *State) ui.View {
        var v = ui.View.init(self, State.view);
        v.after_frame = struct {
            fn call(p: *anyopaque, c: *ui.Context) void {
                const s: *State = @ptrCast(@alignCast(p));
                s.afterFrame(c);
            }
        }.call;
        return v;
    }

    fn currentChoices(self: *const State) Preferences.Choices {
        const theme = if (self.forced_theme == self.gallery.preset) self.preferences.stored.theme else self.gallery.preset;
        var look = self.workspace.customization;
        // `--paper` hides the own colors and those of the system, and forgets neither.
        if (self.forced_theme == self.gallery.preset and look.palette == null) {
            look.palette = self.preferences.stored.look.palette;
            look.follow_system_theme = self.preferences.stored.look.follow_system_theme;
        }
        return .{ .theme = theme, .look = look, .app = self.workspace.settings.choices() };
    }

    pub fn afterFrame(self: *State, c: *ui.Context) void {
        if (c.focus != self.focused) {
            self.focused = c.focus;
            design.revealFocus(c);
        }
        const look = &self.workspace.customization;
        // Any choice of a look replaces the one that `--paper` forced.
        if (self.forced_theme != self.gallery.preset or look.palette != null or look.follow_system_theme or look.accent_swatch != self.preferences.stored.look.accent_swatch) self.forced_theme = null;
        switch (self.preferences.step(self.io, self.data_root, self.currentChoices())) {
            .unchanged => {},
            .waiting => c.frameIn(0.2),
            .saved, .failed => |result| {
                self.workspace.settings.save_failed = result == .failed;
                if (result == .failed) c.changed = true;
            },
        }
        if (!self.components and (self.preview or self.session != null)) {
            self.workspace.afterFrame(c);
        }
        if (self.tray) |tray| {
            var counts = self.workspace.accounts.others;
            counts.add(self.workspace.counts.unread, self.workspace.counts.mentions);
            tray.update(counts, c.input.window_active);
            tray.needs_beat = c.animating;
        }
    }

    fn clearSecrets(self: *State) void {
        self.show_password = false;
        std.crypto.secureZero(u8, self.password.buf.allocatedSlice());
        self.password.set("");
        std.crypto.secureZero(u8, self.token.buf.allocatedSlice());
        self.token.set("");
    }

    pub fn deinit(self: *State) void {
        // A choice made just before closing.
        const choices = self.currentChoices();
        while (self.preferences.step(self.io, self.data_root, choices) == .waiting) {}
        self.preferences.retry(self.io, self.data_root);
        self.workspace.deinit(self.io);
        if (self.pending) |*job| self.finish(job.cancel(self.io));
        self.dropSession();
        self.others.deinit(gpa);
        self.clearFarewell();
        if (self.last_user) |user| gpa.free(user);
        self.setOffer(null);
        if (self.secrets) |*secrets| secrets.deinit();
        self.qr.deinit();
        self.clearSecrets();
        self.password.deinit();
        self.token.deinit();
        self.gallery.query.deinit();
        self.server.deinit();
        self.user.deinit();
    }

    fn setSession(self: *State, next: auth.Session, oauth: ?session_mod.OAuth) void {
        self.dropSession();
        self.session = next;
        self.oauth = oauth;
        self.setOffer(null);
    }

    fn dropSession(self: *State) void {
        if (self.session) |*s| {
            if (self.last_user) |old| gpa.free(old);
            self.last_user = gpa.dupe(u8, s.user_id) catch null;
            s.deinit(gpa);
        }
        self.session = null;
        if (self.oauth) |oauth| oauth.deinit(gpa);
        self.oauth = null;
        self.sync_presence = null;
    }

    /// Takes over a saved account. Its worker shows what is stored, and then asks the server.
    pub fn resumeAccount(self: *State, account: session_mod.Account) void {
        self.restore_checked = true;
        self.setSession(account.session, account.oauth);
        self.session_verified = false;
        self.remembered = true;
        self.workspace.worker.verified = false;
    }

    pub fn setFarewell(self: *State, user_id: ?[]const u8, text: []const u8) void {
        self.clearFarewell();
        self.farewell = .{ .user_id = if (user_id) |id| gpa.dupe(u8, id) catch null else null, .text = text };
    }

    fn clearFarewell(self: *State) void {
        if (self.farewell) |old| if (old.user_id) |user| gpa.free(user);
        self.farewell = null;
    }

    /// Whether another account may take the window. A dialog may hold something that was typed.
    pub fn canLeave(self: *const State) bool {
        return self.pending == null and self.leaving == null and !self.workspace.hasDialog() and !self.workspace.setup.blocksSignOut();
    }

    /// Neither has a session nor does anything to get one.
    pub fn isVacant(self: *const State) bool {
        return self.session == null and self.pending == null and !self.is_adding;
    }

    /// Ends the sign-in that runs. One that was faster still counts.
    pub fn cancelRequest(self: *State) void {
        if (self.pending) |*job| self.finish(job.cancel(self.io));
    }

    /// Before the slot goes: NanoUI keeps what was typed in a field, for undo.
    pub fn forgetView(self: *State, c: *ui.Context) void {
        self.workspace.resetSession(self.io, c);
        for ([_]*const ui.TextBuffer{ &self.server, &self.user, &self.password, &self.token, &self.qr.entry.text }) |field| {
            @TypeOf(self.workspace).purgeEditId(c, field.last_id);
        }
    }

    fn setOffer(self: *State, next: ?BrowserAuth.Offer) void {
        if (self.offer) |*old| old.deinit(gpa);
        self.offer = next;
    }

    /// Null once the form names another server.
    fn currentOffer(self: *const State) ?BrowserAuth.Offer {
        const offer = self.offer orelse return null;
        return if (!self.registering and std.mem.eql(u8, offer.server, self.serverText())) offer else null;
    }

    pub fn serverText(self: *const State) []const u8 {
        return std.mem.trim(u8, self.server.text(), " \t\r\n");
    }

    fn restoreWorkspaceSessionState(self: *State) void {
        if (self.session == null) return;
        self.workspace.worker.sync_presence = self.sync_presence;
        if (!self.session_verified) {
            self.workspace.worker.startOffline();
        } else if (self.workspace_offline) {
            self.workspace.worker.offline = true;
        }
    }

    /// Signing out. A running call stops here and now, before anything waits for the network.
    fn leave(self: *State, c: *ui.Context, kind: PendingKind) void {
        // This frame was built with its pictures.
        c.changed = true;
        if (!self.workspace.leaveCalls(self.io)) return self.logOut(c, kind);
        self.message = null;
        self.pending_kind = kind;
        self.leaving = .{ .kind = kind, .until_ms = self.workspace.calls.nowMs() + CallController.leave_ms };
    }

    fn settleLeaving(self: *State, c: *ui.Context) void {
        const leaving = self.leaving orelse return;
        const calls = &self.workspace.calls;
        if (self.session != null and self.workspace.isLeavingCalls(self.io) and calls.nowMs() < leaving.until_ms) return c.frameIn(0.02);
        self.leaving = null;
        self.pending_kind = .none;
        if (self.session != null) self.logOut(c, leaving.kind);
    }

    fn logOut(self: *State, c: *ui.Context, kind: PendingKind) void {
        self.beginLogout(c, if (kind == .local_logout) .{ .local_logout = .{
            .session = &self.session.?,
            .store = self.secret_store,
            .remembered = self.remembered,
        } } else .{ .logout = .{
            .session = &self.session.?,
            .oauth = self.oauth,
            .store = self.secret_store,
            .remembered = self.remembered,
        } }, kind);
    }

    fn beginLogout(self: *State, c: ?*ui.Context, req: Request, kind: PendingKind) void {
        if (!self.workspace.worker.verified) self.session_verified = false;
        self.workspace_offline = self.workspace.worker.offline or !self.session_verified;
        self.sync_presence = self.workspace.worker.sync_presence;
        self.workspace.resetSession(self.io, c);
        self.start(req, kind);
        if (self.pending == null) self.restoreWorkspaceSessionState();
    }

    fn finish(self: *State, result: Result) void {
        self.pending = null;
        self.pending_kind = .none;
        self.handoff.deinit(gpa);
        self.qr.endJob();
        switch (result) {
            .restored_unavailable => {
                self.store_state = .unavailable;
                self.remember = false;
            },
            .restored_empty => {
                self.store_state = .available;
            },
            .restored_store_error => |msg| {
                self.store_state = .read_failed;
                self.remember = false;
                self.message = msg;
            },
            .restored_invalid => |msg| {
                self.store_state = .available;
                self.message = msg;
            },
            .restored => |account| {
                self.store_state = .available;
                self.resumeAccount(account);
                self.is_new_login = true;
                self.workspace_offline = false;
                self.logout_offline_failed = false;
            },
            .signed_in => |r| {
                self.setSession(r.session, r.oauth);
                self.secrets = r.secrets;
                self.is_qr = false;
                self.is_new_login = true;
                self.session_verified = true;
                self.workspace_offline = false;
                self.remembered = r.remembered;
                self.registering = false;
                self.logout_offline_failed = false;
                self.message = r.warning;
            },
            .signed_out => |r| {
                self.dropSession();
                self.session_verified = false;
                self.workspace_offline = false;
                self.remembered = false;
                self.logout_offline_failed = false;
                self.message = r.warning;
            },
            .logout_failed => |msg| {
                self.logout_offline_failed = true;
                self.message = msg;
                self.restoreWorkspaceSessionState();
            },
            .offer => |offer| self.setOffer(offer),
            .canceled => {},
            .failure => |message| self.message = message,
        }
    }

    fn submit(self: *State) void {
        const server = self.serverText();
        const user = std.mem.trim(u8, self.user.text(), " \t\r\n");
        const password = self.password.text();
        if (server.len == 0 or user.len == 0 or password.len == 0) {
            self.message = i18n.mark("Enter your homeserver, username and password.");
            return;
        }
        if (self.registering and std.mem.findAny(u8, user, "@:") != null) {
            self.message = i18n.mark("Enter a username without @ or a server name.");
            return;
        }
        if (server.len > 2048 or user.len > 255 or password.len > 4096 or self.token.text().len > 4096) {
            self.message = i18n.mark("One of the fields is too long.");
            return;
        }
        const secret = gpa.dupe(u8, password) catch {
            self.message = i18n.mark("Not enough memory.");
            return;
        };
        const token = gpa.dupe(u8, self.token.text()) catch {
            std.crypto.secureZero(u8, secret);
            gpa.free(secret);
            self.message = i18n.mark("Not enough memory.");
            return;
        };
        self.clearSecrets();
        const remember = self.store_state == .available and self.remember;
        const kind: PendingKind = if (self.registering) .register else .sign_in;
        self.start(.{ .authenticate = .{
            .server = server,
            .user = user,
            .password = secret,
            .token = token,
            .registering = self.registering,
            .remember = remember,
            .store = self.secret_store,
        } }, kind);
    }

    /// `method` may borrow from the offer, which stays until the job ends.
    fn submitBrowser(self: *State, method: BrowserAuth.Method) void {
        const server = self.serverText();
        if (server.len == 0 or server.len > 2048) {
            self.message = if (server.len == 0) i18n.mark("Enter your homeserver.") else i18n.mark("One of the fields is too long.");
            return;
        }
        self.clearSecrets();
        self.browser = .waiting;
        self.start(.{ .browser = .{
            .server = server,
            .method = method,
            .handoff = &self.handoff,
            .remember = self.store_state == .available and self.remember,
            .store = self.secret_store,
        } }, .browser);
    }

    fn submitQr(self: *State) void {
        const server = self.serverText();
        if (self.qr.payload == null and (server.len == 0 or server.len > 2048)) {
            self.message = if (server.len == 0) i18n.mark("Enter your homeserver.") else i18n.mark("One of the fields is too long.");
            return;
        }
        self.start(.{ .qr = .{
            .start = self.qr.start(server),
            .progress = &self.qr.progress,
            .remember = self.store_state == .available and self.remember,
            .store = self.secret_store,
        } }, .qr);
        if (self.pending == null) self.qr.endJob();
    }

    /// In place of the form.
    fn qrView(self: *State, c: *ui.Context, system: design.System) void {
        const card = ui.div(c).column().wFull().gap(system.gap);
        defer card.end();
        system.heading(c, system.t("Sign in with a QR code"));
        const is_running = self.pending != null;
        if (is_running) {
            self.qr.view(c, system, self.io, .new);
        } else {
            ui.text(c, system.t("Another device of yours, which is signed in, approves this one and gives it the keys of your encrypted messages."), .{ .size = system.size(.body), .color = c.theme.muted, .wrap = true });
            // The code of the other device names it.
            if (!self.qr.is_entering) _ = system.field(c, &self.server, system.t("Homeserver"), "https://matrix.example.org", false);
            if (self.store_state == .available) _ = design.checkbox(c, system, system.t("Remember this device"), &self.remember);
            if (self.qr.choose(c, system, self.io)) {
                self.submitQr();
                c.changed = true;
            }
            if (self.message) |message| ui.text(c, system.tr(message), .{ .size = system.size(.body), .color = system.tokens.@"error", .wrap = true });
        }
        if (!system.secondary(c, if (is_running) system.t("Cancel") else system.t("Back"), .fill)) return;
        c.changed = true;
        // Tells the other device, which can take a moment. A sign-in that was faster than the click still counts.
        if (is_running) return self.finish(self.pending.?.cancel(self.io));
        self.message = null;
        if (self.qr.is_entering) self.qr.is_entering = false else self.is_qr = false;
        self.qr.entry.clear();
    }

    fn openBrowser(self: *State, url: []const u8) void {
        self.browser = if (MessageText.open_url(url)) .opened else .failed;
    }

    fn waitingView(self: *State, c: *ui.Context, system: design.System) void {
        const card = ui.div(c).column().wFull().gap(system.gap);
        defer card.end();
        const url = self.handoff.get();
        if (url) |address| if (self.browser == .waiting) self.openBrowser(address);
        ui.text(c, if (url == null) system.t("Asking the server how to sign in…") else system.t("Waiting for sign-in in your browser…"), .{ .size = system.size(.message), .weight = .medium, .wrap = true });
        if (url) |address| {
            const failed = self.browser == .failed;
            ui.text(c, if (failed) system.t("The browser could not be opened.") else system.t("Finish there and then come back. Zatrix goes on by itself."), .{ .size = system.size(.body), .color = if (failed) system.tokens.@"error" else c.theme.muted, .wrap = true });
            if (system.primary(c, system.t("Open browser again"))) self.openBrowser(address);
        }
        if (system.secondary(c, system.t("Cancel"), .fill)) {
            // A sign-in that was faster than the click still counts.
            self.finish(self.pending.?.cancel(self.io));
            c.changed = true;
        }
    }

    // The form stays hidden and its buffers remain alive until the job joins.
    fn start(self: *State, req: Request, kind: PendingKind) void {
        self.message = null;
        self.pending_kind = kind;
        self.done.store(false, .monotonic);
        self.pending = self.io.concurrent(Request.run, .{ req, self.io, &self.done }) catch {
            if (req == .authenticate) req.authenticate.deinit();
            self.pending_kind = .none;
            self.message = i18n.mark("Cannot start a background task.");
            return;
        };
    }

    pub fn view(self: *State, c: *ui.Context) void {
        const window_active = c.input.window_active;
        defer c.input.window_active = window_active;
        self.hideInput(c);
        self.settleRequests();
        self.step(c);
        self.draw(c);
    }

    /// Nobody reads in a hidden window, and not every system says at once that it is not active.
    pub fn hideInput(self: *State, c: *ui.Context) void {
        if (self.tray) |tray| if (tray.isHidden()) {
            c.input.window_active = false;
        };
    }

    /// Takes the result of the job that ended, and begins to restore the saved accounts.
    pub fn settleRequests(self: *State) void {
        if (self.pending) |*job| if (self.done.load(.acquire)) {
            self.finish(job.await(self.io));
        };
        if (!self.restore_checked and !self.preview and !self.components and self.session == null and self.pending == null) {
            self.restore_checked = true;
            if (self.secret_store.isAlwaysUnavailable()) {
                self.store_state = .unavailable;
                self.remember = false;
            } else {
                self.others.deinit(gpa);
                self.others = .{};
                self.start(.{ .restore = .{ .store = self.secret_store, .others = &self.others } }, .restore);
            }
        }
    }

    /// Lets the session go on, on the screen or not.
    pub fn step(self: *State, c: *ui.Context) void {
        self.workspace.system_locale = self.system_locale;
        if (self.pending == null) if (self.session) |*s| {
            if (self.secrets) |secrets| self.workspace.setup.receive(secrets);
            self.secrets = null;
            self.workspace.worker.oauth = self.oauth;
            if (self.workspace.pollWorker(self.io, self.data_root, s, self.secret_store, self.remembered)) |reason| {
                self.workspace.resetSession(self.io, c);
                self.dropSession();
                self.session_verified = false;
                self.workspace_offline = false;
                self.remembered = false;
                self.logout_offline_failed = false;
                self.message = reason;
                c.changed = true;
            } else {
                if (self.workspace.worker.verified) self.session_verified = true;
                self.workspace_offline = self.workspace.worker.offline;
            }
        };

        self.settleLeaving(c);

        // Here, so that signing out still closes what is shown.
        self.workspace.pumpNotifications(c, self.io);
    }

    pub fn draw(self: *State, c: *ui.Context) void {
        if (self.is_dark) |isDark| design.followSystem(isDark(), &self.gallery.preset, &self.workspace.customization);
        var look = self.workspace.customization;
        look.high_contrast = look.high_contrast or c.access.increase_contrast;
        var system = design.presets[self.gallery.preset].withCustomization(look);
        system.locale = self.workspace.settings.language.resolve(self.system_locale);
        system.os = self.os;
        system.apply(c);
        const tk = system.tokens;
        // Fields, lists and their undo history belong to one account only.
        if (self.serial > 0) ui.key(c, c.print("account:{d}", .{self.serial}));
        const root = ui.div(c).column().sizeFull().bg(c.theme.background);
        // After the end of it.
        defer if (system.rtl) rtl.mirror(c, root.index);
        defer root.end();
        self.text_menu.begin(c);
        defer self.text_menu.view(c, system);
        const in_workspace = !self.components and self.pending == null and self.leaving == null and (self.preview or self.session != null);
        if (self.wants_settings) {
            self.wants_settings = false;
            if (in_workspace) self.workspace.askSettings(c);
        }
        if (!in_workspace) {
            const compact_bar = c.size.w < design.space.compact_breakpoint;
            const bar = ui.div(c).row().wFull().h(46).itemsCenter().justifyBetween().px(if (compact_bar) 12 else 20).bg(tk.surface_lowest);
            defer bar.end();
            design.brand(c);
            if (self.components and self.pending == null and design.link(c, system, system.t("Back"))) {
                self.components = false;
                self.clearSecrets();
            }
            if (self.is_adding and design.link(c, system, system.t("Back to accounts"))) {
                self.wants_back = true;
                c.changed = true;
            }
        }
        if (!in_workspace) design.hLine(c, tk.outline_variant);
        if (!in_workspace and !self.components) self.workspace.viewLink(c, system);
        if (self.components) return self.gallery.view(c, system, &self.workspace.customization);
        if (self.farewell) |about| {
            const words = if (about.user_id) |user| c.print("{s}: {s}", .{ design.clip(design.localpart(user)), system.tr(about.text) }) else system.tr(about.text);
            if (design.statusBanner(c, system, .warning, words, system.t("Dismiss"), .warning)) {
                self.clearFarewell();
                c.changed = true;
            }
        }
        if (in_workspace) {
            if (self.message != null or self.logout_offline_failed) {
                const notice = ui.div(c).row().wFull().itemsCenter().gap(10).px(16).py(6).bg(tk.warning_container);
                defer notice.end();
                if (self.message) |msg| ui.text(c, system.tr(msg), .{ .size = system.size(.body), .color = tk.on_warning_container });
                if (self.logout_offline_failed and !self.workspace.setup.blocksSignOut() and design.link(c, system, system.t("Sign out on this device"))) self.workspace.askSignOut(c, .device);
            }
            const ws_action = self.workspace.view(c, system, self.io, self.data_root, if (self.session) |*s| s else null, &self.gallery.preset);
            if (ws_action == .local_sign_out) {
                self.leave(c, .local_logout);
            } else if (ws_action == .sign_out) {
                if (self.session != null) {
                    self.leave(c, .logout);
                } else if (self.preview) {
                    self.workspace.resetSession(self.io, c);
                    self.preview = false;
                }
            }
            return;
        }
        const content = ui.div(c).row().wFull().grow();
        defer content.end();
        if (c.size.w >= design.space.compact_breakpoint) {
            const art = ui.div(c).column().w(c.size.w * 0.46).hFull().bg(if (c.theme.dark) tk.surface_lowest else tk.surface_low).center().p(24);
            design.artwork(c);
            art.end();
            design.vLine(c, tk.outline_variant);
        }
        const panel = ui.div(c).column().grow().hFull().scrollY().itemsCenter().px(22);
        defer panel.end();
        ui.spacer(c);
        const form = ui.div(c).column().wFull().maxW(380).gap(system.gap).py(16);
        defer {
            form.end();
            ui.spacer(c);
        }
        if (self.pending != null or self.leaving != null) {
            c.animating = true;
            if (self.pending_kind == .browser) return self.waitingView(c, system);
            if (self.pending_kind == .qr) return self.qrView(c, system);
            const status = switch (self.pending_kind) {
                .restore => system.t("Restoring session…"),
                .register => system.t("Creating account…"),
                .logout, .local_logout => system.t("Signing out…"),
                .sign_in, .browser, .qr, .none => system.t("Signing in…"),
            };
            const card = design.sectionCard(c, system);
            ui.text(c, status, .{ .size = system.size(.message), .weight = .medium });
            card.end();
            return;
        }
        if (self.is_qr) return self.qrView(c, system);
        {
            const form_card = ui.div(c).column().wFull().p(if (c.size.w < 460) 16 else 22).gap(system.gap).rounded(system.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
            defer form_card.end();
            {
                const intro = ui.div(c).column().wFull().gap(4).pb(2);
                defer intro.end();
                system.heading(c, if (self.registering) system.t("Create a Matrix account") else system.t("Sign in to Matrix"));
                ui.text(c, if (self.registering) system.t("Choose a username on your homeserver.") else system.t("Use your existing Matrix account."), .{ .color = c.theme.muted, .size = system.size(.body), .wrap = true });
            }
            const server_enter = system.field(c, &self.server, system.t("Homeserver"), "https://matrix.example.org", false);
            const offer = self.currentOffer();
            const has_password = if (offer) |o| o.flows.supportsPassword() else true;
            const user_enter = has_password and system.field(c, &self.user, if (self.registering) system.t("Username") else system.t("Username or Matrix ID"), if (self.registering) system.t("name") else "@name:example.org", false);
            const submitted = has_password and system.fieldSecret(c, &self.password, system.t("Password"), system.t("Enter password"), &self.show_password);
            const token_submitted = self.registering and system.field(c, &self.token, system.t("Registration token (optional)"), system.t("Invitation token"), true);
            // Move focus after building all fields so Enter reaches only one field.
            if (server_enter and has_password) self.user.focus();
            if (user_enter) self.password.focus();
            if (self.registering and submitted) self.token.focus();
            if (server_enter or user_enter or (self.registering and submitted)) c.changed = true;
            const storage = ui.div(c).column().wFull().gap(6);
            if (self.store_state == .available) {
                _ = design.checkbox(c, system, system.t("Remember this device"), &self.remember);
            } else if (self.store_state == .read_failed) {
                const lock_card = ui.div(c).column().wFull().p(10).gap(6).rounded(system.radius).bg(tk.surface).border(tk.warning).borderW(1);
                {
                    const hdr = ui.div(c).row().wFull().itemsCenter().gap(8);
                    const ico = ui.div(c).size(28, 28).rounded(system.radius_sm).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
                    design.icon(c, .lock, 15, tk.warning);
                    ico.end();
                    const col = ui.div(c).column().grow().gap(1);
                    ui.text(c, system.t("Keyring locked"), .{ .size = system.size(.label), .weight = .semibold, .color = system.theme.text });
                    ui.text(c, system.t("Unlock to restore your active session."), .{ .size = system.size(.caption), .color = tk.on_surface_variant, .wrap = true });
                    col.end();
                    hdr.end();
                }
                const notice = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(4);
                ui.text(c, system.t("System keyring unavailable. Sessions stay in memory only."), .{ .size = system.size(.caption), .color = c.theme.muted, .wrap = true });
                if (design.link(c, system, system.t("Retry keyring"))) {
                    self.restore_checked = false;
                    self.message = null;
                    c.changed = true;
                }
                notice.end();
                lock_card.end();
            } else {
                ui.text(c, system.t("System keyring unavailable. Sessions stay in memory only."), .{ .size = system.size(.label), .color = c.theme.muted, .wrap = true });
            }
            ui.text(c, system.t("Messages are cached unencrypted on this device, even after sign-out."), .{ .size = system.size(.label), .color = c.theme.muted, .wrap = true });
            storage.end();
            var wants_submit = false;
            var wants_browser = false;
            if (has_password) {
                const buttons = ui.div(c).row().wFull().gap(8);
                defer buttons.end();
                wants_submit = system.primary(c, if (self.registering) system.t("Create account") else system.t("Sign in"));
                wants_browser = !self.registering and offer == null and system.secondary(c, system.t("Continue in browser"), .auto);
            }
            if (wants_submit or (submitted and !self.registering) or token_submitted) self.submit();
            if (offer) |o| {
                var chosen: ?BrowserAuth.Method = if (system.secondary(c, system.t("Sign in with SSO"), .fill)) .{ .sso = null } else null;
                for (o.providers()) |provider| {
                    ui.key(c, provider.id);
                    if (system.secondary(c, system.fmt(c, "Continue with {s}", .{design.clip(provider.name)}), .fill)) chosen = .{ .sso = provider.id };
                }
                if (chosen) |method| self.submitBrowser(method);
            } else if (wants_browser) self.submitBrowser(.discover);
            if (self.message) |message| {
                const err_box = ui.div(c).row().wFull().px(8).py(5).gap(6).itemsCenter().rounded(system.radius).bg(tk.error_container).border(tk.@"error").borderW(1);
                design.icon(c, .warning, 13, tk.on_error_container);
                ui.text(c, system.tr(message), .{ .size = system.size(.label), .color = tk.on_error_container, .wrap = true });
                err_box.end();
            }
        }
        if (self.pending != null) c.animating = true;
        {
            const footer = ui.div(c).row().wFull().justifyCenter().gap(8).wrapRows(4);
            defer footer.end();
            if (self.session == null and self.pending == null and design.link(c, system, if (self.registering) system.t("Back to sign in") else system.t("Create account"))) {
                self.registering = !self.registering;
                self.message = null;
                self.details = false;
                self.clearSecrets();
            }
            // Without encryption, the other device has nothing to give.
            if (Inbox.Crypto.enabled and !self.registering and self.pending == null and design.link(c, system, system.t("QR sign-in"))) {
                self.is_qr = true;
                self.message = null;
                self.clearSecrets();
                c.changed = true;
            }
            if (design.link(c, system, if (self.details) system.t("Close") else system.t("About this build"))) self.details = !self.details;
        }
        if (self.details) ui.text(c, if (self.store_state == .available)
            system.t("Zatrix is experimental. It keeps you signed in through the system keyring, if you want.")
        else
            system.t("Zatrix is experimental. You stay signed in until it closes."), .{ .size = system.size(.body), .color = c.theme.muted, .wrap = true });
        if (self.details and !Inbox.Crypto.enabled) ui.text(c, system.t("It was built without encryption (-Dcrypto=true turns it on)."), .{ .size = system.size(.body), .color = c.theme.muted, .wrap = true });
    }
};

test {
    _ = SecretStore;
    _ = Notify;
    _ = session_mod;
    _ = Inbox;
    _ = @import("Workspace.zig");
    _ = @import("multi_account_test.zig");
    _ = @import("wake_test.zig");
    _ = @import("Mp4.zig");
    _ = @import("calls_transport_test.zig");
    _ = @import("calls_sfu_test.zig");
    _ = @import("calls/Cameras.zig");
    _ = @import("calls/Sdp.zig");
    _ = @import("calls/PeerAdapter.zig");
    _ = @import("calls_test.zig");
    _ = @import("calls_ui_test.zig");
    _ = @import("rtc_rooms_test.zig");
    _ = @import("rtc_membership_test.zig");
    _ = @import("rtc_auth_test.zig");
    _ = @import("rtc_ui_test.zig");
    _ = @import("Mp4Video.zig");
    _ = @import("Mp4Sound.zig");
    _ = @import("ui/Home.zig");
    _ = @import("ui/Highlight.zig");
    _ = @import("ui/MessageText.zig");
    _ = @import("client/MathRender.zig");
    _ = @import("math_test.zig");
    _ = @import("client/LinkPreview.zig");
    _ = @import("client/Feedback.zig");
    _ = @import("ui/Feedback.zig");
    _ = @import("link_preview_test.zig");
    _ = @import("client/Direct.zig");
    _ = @import("direct_test.zig");
    _ = @import("rooms_test.zig");
    _ = @import("room_snapshot_test.zig");
    _ = @import("sections_test.zig");
    _ = @import("room_list_test.zig");
    _ = @import("room_drag_test.zig");
    _ = @import("context_menu_test.zig");
    _ = @import("member_list_test.zig");
    _ = @import("ignore_test.zig");
    _ = @import("ui/Sections.zig");
    _ = @import("space_avatars_test.zig");
    _ = @import("space_order_test.zig");
    _ = @import("deeplink_test.zig");
    _ = SingleInstance;
    _ = @import("dialog_test.zig");
    _ = @import("z9_desktop_test.zig");
    _ = i18n;
    _ = shortcuts;
    _ = @import("Palette.zig");
    _ = @import("ui/TimelineRows.zig");
    _ = @import("ui/Tray.zig");
    _ = @import("registration.zig");
    _ = @import("relations_test.zig");
    _ = @import("threads_test.zig");
    _ = @import("mentions_test.zig");
    _ = Inbox.Locations;
    _ = Inbox.Polls;
    _ = Inbox.Spoilers;
    _ = Inbox.Receipts;
    _ = Inbox.EventSource;
    _ = @import("polls_test.zig");
    _ = @import("locations_test.zig");
    _ = @import("client/Math.zig");
    _ = @import("client/RichText.zig");
    _ = @import("client/Emotes.zig");
    _ = @import("rich_messages_test.zig");
    _ = @import("packs_test.zig");
    _ = @import("receipts_spoilers_report_test.zig");
    _ = @import("encryption_test.zig");
    _ = @import("client/BrowserAuth.zig");
    _ = @import("oauth_test.zig");
    _ = @import("devices_test.zig");
    _ = Inbox.Presence;
    _ = @import("presence_test.zig");
    _ = @import("account_test.zig");
    _ = @import("notifications_test.zig");
    _ = @import("moderation_test.zig");
    _ = @import("room_advanced_test.zig");
    _ = @import("unread_upgrade_test.zig");
    _ = @import("profile_test.zig");
    _ = @import("search_tests.zig");
    _ = Inbox.SlidingSync;
    _ = @import("sliding_sync_test.zig");
    _ = @import("ui/ExportChat.zig");
    _ = @import("ui/QrView.zig");
    _ = @import("qr_login_test.zig");
    _ = @import("timeline_find_test.zig");
    _ = @import("export_chat_test.zig");
    _ = @import("slash_commands_test.zig");
    _ = @import("spellcheck_test.zig");
    _ = @import("timeline_test.zig");
    _ = @import("conversation_test.zig");
    _ = @import("sidebars_test.zig");
    _ = @import("thumbnails_test.zig");
    _ = @import("media_player_test.zig");
    _ = @import("playback_test.zig");
    _ = @import("voice_test.zig");
    _ = @import("OggOpus.zig");
    _ = @import("sandbox.zig");
    _ = SoundHelper;
    _ = @import("Sound.zig");
    _ = @import("Recorder.zig");
    _ = @import("SystemVideo.zig");
    _ = @import("Video.zig");
    _ = @import("Cover.zig");
    _ = @import("app_id.zig");
    _ = @import("yuv.zig");
}

test "--version prints the version of the package and opens no window" {
    const exe = @import("Sound.zig").test_helper orelse return error.SkipZigTest;
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ exe, "--version" } });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("zatrix " ++ @import("build_options").version ++ "\n", result.stdout);
    try std.testing.expect(result.term.success());
}

test "build details open and close without a session" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix"));
    try tester.clickText("About this build");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix is experimental. You stay signed in until it closes."));
    try tester.clickText("Close");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("About this build"));
    try std.testing.expect(!state.details);
}

test "build details Close link stays reachable near the bottom edge" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 400 });
    defer tester.deinit();
    tester.settle(0.2);
    const about = tester.findText("About this build") orelse return error.TextNotFound;
    tester.resize(800, @ceil(about.y + about.h + 8));
    tester.settle(0.2);
    try tester.clickText("About this build");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix is experimental. You stay signed in until it closes."));
    try tester.clickText("Close");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("About this build"));
    try std.testing.expect(!state.details);
}

test "the counts for the tray add up the rooms and end with the session" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1160, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expectEqual(3 + 2, state.workspace.counts.unread);
    try std.testing.expectEqual(1, state.workspace.counts.mentions);
    state.workspace.resetSession(state.io, &tester.ctx);
    try std.testing.expectEqual(0, state.workspace.counts.unread + state.workspace.counts.mentions);
}

test "empty sign-in stays offline and explains required fields" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Sign in");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Enter your homeserver, username and password."));
}

test "insecure remote URL is rejected and the password is cleared" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("https://matrix.example.org");
    tester.typeText("http://matrix.test");
    try tester.clickText("@name:example.org");
    tester.typeText("alice");
    try tester.clickText("Enter password");
    tester.typeText("synthetic");
    try std.testing.expect(!tester.hasText("synthetic"));
    tester.key(.enter);
    try settleRequest(&state, &tester);
    try std.testing.expect(state.password.text().len == 0);
    try std.testing.expect(tester.hasText("Enter a valid HTTPS homeserver URL."));
    try tester.clickText("Enter password");
    _ = tester.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expect(state.password.text().len == 0);
}

/// Opens Settings from the user dock when needed, clicks Sign out and confirms it.
pub fn clickSignOut(tester: *ui.Tester) !void {
    if (!tester.hasText("Sign out")) {
        const rect = labelRect(tester, "Settings (Ctrl+,)", 0) orelse labelRect(tester, "Settings", 0) orelse return error.MissingButton;
        tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        tester.settle(0.1);
    }
    try tester.clickText("Sign out");
    try confirmSignOut(tester);
}

fn clickLocalSignOut(tester: *ui.Tester) !void {
    try tester.clickText("Sign out on this device");
    try confirmSignOut(tester);
}

pub fn confirmSignOut(tester: *ui.Tester) !void {
    tester.settle(0.1);
    if (!tester.hasText("Sign out?")) return error.SignOutWithoutQuestion;
    // Wait briefly for the async device/backup risk check to settle so the confirm button does not shift
    // mid-click. Minimal test servers return 404 for /devices, so `.checking` may stay and click "Sign out anyway".
    const io = std.Io.Threaded.global_single_threaded.io();
    for (0..200) |_| {
        if (!tester.hasText("Still checking your devices and your key backup…")) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        tester.settle(0.05);
    }
    if (!tester.hasText("Sign out?")) return error.SignOutWithoutQuestion;
    try tester.clickText(if (tester.hasText("Sign out anyway")) "Sign out anyway" else "Sign out");
}

pub fn hasAccount(tester: *ui.Tester, user_id: []const u8) bool {
    for (tester.ctx.a11y_items.items) |item| {
        if (std.mem.startsWith(u8, item.label, "Account, ") and std.mem.find(u8, item.label, design.localpart(user_id)) != null) return true;
    }
    return false;
}

pub fn settleRequest(state: *State, tester: *ui.Tester) !void {
    for (0..1600) |_| {
        tester.settle(0.05);
        if (state.pending == null) {
            // It appears late and would move the rows that a test clicks.
            state.workspace.setup.banner_dismissed = true;
            return;
        }
        try std.Io.sleep(state.io, .fromMilliseconds(20), .awake);
    }
    return error.RequestTimeout;
}

test "dark by default, components change the app theme without losing the form" {
    var state: State = .{ .io = std.testing.io, .components = true };
    defer state.deinit();
    state.user.set("alice");
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.ctx.theme.dark);
    try std.testing.expect(tester.hasText("Buttons"));
    try tester.clickText("Paper");
    tester.settle(0.2);
    try std.testing.expect(!tester.ctx.theme.dark);
    try tester.clickText("Back");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Sign in"));
    try std.testing.expect(!tester.hasText("UI components"));
    try std.testing.expectEqualStrings("alice", state.user.text());
    try std.testing.expect(!tester.ctx.theme.dark);
}

test "component examples filter rooms and remain reachable on narrow windows" {
    var state: State = .{ .io = std.testing.io, .components = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Find a room");
    tester.typeText("MOR");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Morgan"));
    try std.testing.expect(!tester.hasText("Zatrix design"));
    try tester.clickText("Clear search");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix design"));
    tester.resize(375, 640);
    tester.settle(0.2);
    try tester.clickText("Cobalt");
    tester.settle(0.2);
    try std.testing.expectEqual(@as(usize, 2), state.gallery.preset);
    try tester.clickText("Back");
    tester.settle(0.2);
    try tester.clickText("Sign in");
    tester.settle(0.2);
    try std.testing.expect(state.message != null);
}

test "registration uses a local username and never carries secrets across forms" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 375, .height = 640 });
    defer tester.deinit();
    state.server.set("https://matrix.test");
    state.user.set("@alice:matrix.test");
    state.password.set("synthetic");
    tester.settle(0.2);
    try tester.clickText("Create account");
    tester.settle(0.2);
    try std.testing.expect(state.password.text().len == 0);
    state.password.set("synthetic");
    try tester.clickText("Create account");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Enter a username without @ or a server name."));
    // With the error the form can be taller than the window, depending on the system font.
    tester.scroll(187, 320, -400);
    tester.settle(0.2);
    try tester.clickText("Back to sign in");
    tester.settle(0.2);
    try std.testing.expect(state.password.text().len == 0);
    try std.testing.expect(tester.hasText("Sign in"));
}

test "Enter advances from the registration password to the invitation token" {
    var state: State = .{ .io = std.testing.io, .registering = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Enter password");
    tester.typeText("synthetic");
    tester.key(.enter);
    tester.settle(0.2);
    try std.testing.expect(state.message == null);
    tester.typeText("invitation");
    try std.testing.expect(state.token.text().len == 10);
    try tester.clickText("Back to sign in");
    tester.settle(0.2);
    try std.testing.expect(state.token.text().len == 0);
}

test "workspace opens a selected room and filters the list" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    state.preview = true;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Direct messages"));
    try tester.clickText("Engineering");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Encrypted message"));
    state.workspace.query.set("engin");
    tester.settle(0.2);
    try std.testing.expect(!tester.hasText("Zatrix design"));
}

test "failed refresh warns even when a cached message remains visible" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    state.workspace.reader.failed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Could not refresh messages"));
}

test "compact workspace navigates between rooms and timeline" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 375, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Engineering");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Encrypted message"));
    try tester.clickText("Rooms");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Direct messages"));
    try std.testing.expect(!tester.hasText("Encrypted message"));
}

test "keyring unavailability explains memory-only mode and hides Remember this device" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 640 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("System keyring unavailable. Sessions stay in memory only."));
    try std.testing.expect(!tester.hasText("Remember this device"));
}

test "Remember this device is opt-in when the secret store is available" {
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();
    var state: State = .{ .io = std.testing.io, .secret_store = fake.store() };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 640 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    try std.testing.expect(!state.remember);
    try std.testing.expect(tester.hasText("Remember this device"));
    try tester.clickText("Remember this device");
    tester.settle(0.2);
    try std.testing.expect(state.remember);
}

/// Right of the rail and the room list.
const main_area = 330;

/// Where an element with this label for screen readers is, at `min_x` or right of it.
fn labelRect(tester: *ui.Tester, label: []const u8, min_x: f32) ?ui.Rect {
    for (tester.ctx.a11y_items.items) |item| {
        if (!std.mem.eql(u8, item.label, label)) continue;
        const rect = tester.ctx.rects.get(item.id) orelse continue;
        if (rect.x >= min_x) return rect;
    }
    return null;
}

fn textRect(tester: *ui.Tester, text: []const u8, min_x: f32) ?ui.Rect {
    for (tester.ctx.nodes.items) |n| if (n.content == .text and n.rect.x >= min_x and std.mem.eql(u8, n.content.text.str, text)) return n.rect;
    return null;
}

fn countText(tester: *ui.Tester, text: []const u8) usize {
    var n: usize = 0;
    for (tester.ctx.nodes.items) |node| n += @intFromBool(node.content == .text and std.mem.eql(u8, node.content.text.str, text));
    return n;
}

fn clickRect(tester: *ui.Tester, rect: ?ui.Rect) !void {
    const r = rect orelse return error.MissingElement;
    tester.click(r.x + r.w / 2, r.y + r.h / 2);
    tester.settle(0.2);
}

fn waitText(state: *State, tester: *ui.Tester, text: []const u8) !void {
    for (0..4000) |_| {
        tester.settle(0.05);
        if (tester.hasText(text)) return;
        try std.Io.sleep(state.io, .fromMilliseconds(15), .awake);
    }
    return error.TextTimeout;
}

pub fn expectNoSecretsInDir(io: std.Io, root: []const u8, secrets: []const []const u8) !void {
    const dir_path = try std.fs.path.join(gpa, &.{ root, "zatrix" });
    defer gpa.free(dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    var checked: usize = 0;
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // SQLite removes its temporary files when it likes.
        const data = dir.readFileAlloc(io, entry.name, gpa, .limited(4 * 1024 * 1024)) catch |err| if (err == error.FileNotFound) continue else return err;
        defer gpa.free(data);
        checked += 1;
        for (secrets) |secret| {
            try std.testing.expect(std.mem.find(u8, data, secret) == null);
        }
    }
    try std.testing.expect(checked > 0);
}

test "remembered sign-in restores cached rooms offline without sending, verifies on retry, never writes secrets to SQLite, and clears on logout" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"synthetic_access_tok_99\",\"refresh_token\":\"synthetic_refresh_tok_99\"}" };
            }
            if (std.mem.endsWith(u8, target, "/whoami")) {
                if (mode == 1) return .{ .status = "503 Service Unavailable", .body = "{}" };
                if (mode == 2) return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"revoked\",\"soft_logout\":true}" };
                return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                _ = s.sync_calls.fetchAdd(1, .monotonic);
                if (mode == 1) return .{ .status = "503 Service Unavailable", .body = "{}" };
                return .{
                    .status = "200 OK",
                    .body = "{\"next_batch\":\"b1\",\"rooms\":{\"join\":{\"!r1:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$n1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Saved room\"}}]},\"timeline\":{\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$m1\",\"origin_server_ts\":3720000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Offline visible\"}}]}}}}}",
                };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                _ = s.logout_calls.fetchAdd(1, .monotonic);
                if (mode == 3) return .{ .status = "503 Service Unavailable", .body = "{}" };
                return .{ .status = "200 OK", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    // 1. Sign in with Remember this device enabled and sync a room into SQLite.
    {
        var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
        defer tester.deinit();
        try settleRequest(&state, &tester);
        state.server.set(base_url);
        state.user.set("alice");
        state.password.set("synthetic_pw_secret");
        try tester.clickText("Remember this device");
        tester.settle(0.1);
        try tester.clickText("Sign in");
        try settleRequest(&state, &tester);
        try std.testing.expect(state.remembered);
        try std.testing.expect(fake.hasSaved(io));
        try waitText(&state, &tester, "Offline visible");
    }

    // Verify neither password nor tokens appear anywhere in data_root files / SQLite.
    try expectNoSecretsInDir(io, root, &.{ "synthetic_pw_secret", "synthetic_access_tok_99", "synthetic_refresh_tok_99" });

    // 2. Restart while server is transiently unavailable (503):
    //    saved credentials stay intact, cached room + message appear without firing /sync.
    const sync_before_offline = server.sync_calls.load(.acquire);
    server.mode.store(1, .release);
    {
        var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
        defer tester.deinit();
        try settleRequest(&state, &tester);
        try waitText(&state, &tester, "Offline visible");
        try std.testing.expect(tester.hasText("Saved room"));
        try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");
        try std.testing.expect(fake.hasSaved(io));
        try std.testing.expectEqual(sync_before_offline, server.sync_calls.load(.acquire));

        // 3. Bring server back online, click Retry, verify live sync resumes, then sign out.
        server.mode.store(0, .release);
        try tester.clickText("Retry");
        try waitText(&state, &tester, "Synced");
        try std.testing.expect(server.sync_calls.load(.acquire) > sync_before_offline);

        try clickSignOut(&tester);
        try settleRequest(&state, &tester);
        try std.testing.expect(state.session == null);
        try std.testing.expect(!fake.hasSaved(io));
        try std.testing.expectEqual(@as(usize, 1), server.logout_calls.load(.acquire));
    }
}

test "unchecked Remember this device keeps session memory-only and offline sign-out can clear locally" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_mem\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"b1\"}" };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                if (mode == 1) return .{ .status = "503 Service Unavailable", .body = "{}" };
                return .{ .status = "200 OK", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    // Sign in WITHOUT checking Remember this device -> nothing saved.
    {
        var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
        defer tester.deinit();
        try settleRequest(&state, &tester);
        state.server.set(base_url);
        state.user.set("alice");
        state.password.set("synthetic");
        try tester.clickText("Sign in");
        try settleRequest(&state, &tester);
        try std.testing.expect(state.session != null);
        try std.testing.expect(!state.remembered);
        try std.testing.expect(!fake.hasSaved(io));
        try std.testing.expectEqual(@as(usize, 0), fake.save_calls);
    }

    // Sign in WITH Remember this device, then try logout while server is down -> Sign out on this device clears credentials.
    server.mode.store(1, .release);
    {
        var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
        defer tester.deinit();
        try settleRequest(&state, &tester);
        state.server.set(base_url);
        state.user.set("alice");
        state.password.set("synthetic");
        try tester.clickText("Remember this device");
        tester.settle(0.1);
        try tester.clickText("Sign in");
        try settleRequest(&state, &tester);
        try std.testing.expect(fake.hasSaved(io));

        try clickSignOut(&tester);
        try settleRequest(&state, &tester);
        try std.testing.expect(state.session != null);
        try std.testing.expect(fake.hasSaved(io));
        try std.testing.expect(tester.hasText("Sign out on this device"));

        try clickLocalSignOut(&tester);
        try settleRequest(&state, &tester);
        try std.testing.expect(state.session == null);
        try std.testing.expect(!fake.hasSaved(io));
        try std.testing.expect(tester.hasText("Sign in to Matrix"));
    }
}

test "locked keyring preserves saved credentials and Retry keyring restores once unlocked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/whoami")) {
                return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"b1\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_locked",
    });
    defer seed_session.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &seed_session, null);
    fake.fail_load = true;

    var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    try std.testing.expect(state.session == null);
    try std.testing.expect(fake.hasSaved(io));
    try std.testing.expect(tester.hasText("Retry keyring"));

    fake.fail_load = false;
    try tester.clickText("Retry keyring");
    try settleRequest(&state, &tester);
    try std.testing.expect(state.session != null);
    try std.testing.expect(tester.hasText("alice"));
    try std.testing.expect(hasAccount(&tester, "@alice:matrix.test"));
}

test "invalid saved session clears credentials and returns to sign-in" {
    const io = std.testing.io;
    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/whoami")) {
                if (s.mode.load(.acquire) == 1) {
                    return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"OTHER\"}" };
                }
                return .{ .status = "401 Unauthorized", .body = "{\"errcode\":\"M_UNKNOWN_TOKEN\",\"error\":\"revoked\",\"soft_logout\":true}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_revoked",
        .refresh_token = "ref_revoked",
    });
    defer seed_session.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &seed_session, null);

    {
        var state: State = .{ .io = io, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
        defer tester.deinit();
        try settleRequest(&state, &tester);
        // The worker asks the server, also without a cache as here.
        try waitText(&state, &tester, session_mod.invalid_session_message);
        try std.testing.expect(state.session == null);
        try std.testing.expect(!fake.hasSaved(io));
        try std.testing.expect(tester.hasText(session_mod.invalid_session_message));
        try std.testing.expect(tester.hasText("Sign in to Matrix"));
    }

    // Mismatched device_id from whoami must also clear saved credentials and return to sign-in.
    server.mode.store(1, .release);
    try session_mod.save(fake.store(), io, gpa, &seed_session, null);
    {
        var state: State = .{ .io = io, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
        defer tester.deinit();
        try settleRequest(&state, &tester);
        try waitText(&state, &tester, session_mod.mismatched_session_message);
        try std.testing.expect(state.session == null);
        try std.testing.expect(!fake.hasSaved(io));
        try std.testing.expect(tester.hasText(session_mod.mismatched_session_message));
    }
}

test "failed logout and task-start failure preserve offline unverified state and block sync until whoami verifies" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/whoami")) {
                _ = s.whoami_calls.fetchAdd(1, .monotonic);
                if (mode == 0) return .{ .status = "503 Service Unavailable", .body = "{}" };
                return .{ .status = "200 OK", .body = "{\"user_id\":\"@alice:matrix.test\",\"device_id\":\"OTHER\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                _ = s.sync_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"b1\"}" };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                _ = s.logout_calls.fetchAdd(1, .monotonic);
                return .{ .status = "503 Service Unavailable", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_offline_unverified",
    });
    defer seed_session.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &seed_session, null);

    var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");
    try std.testing.expectEqual(@as(usize, 0), server.sync_calls.load(.acquire));

    // 1. Task-start failure on Sign out must keep offline/unverified state and never start /sync.
    var failing_vtable = io.vtable.*;
    failing_vtable.concurrent = struct {
        fn fail(_: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) std.Io.ConcurrentError!*std.Io.AnyFuture {
            return error.ConcurrencyUnavailable;
        }
    }.fail;
    const failing_io: std.Io = .{ .userdata = io.userdata, .vtable = &failing_vtable };
    state.io = failing_io;
    try clickSignOut(&tester);
    tester.settle(0.1);
    try std.testing.expect(state.pending == null);
    try std.testing.expect(state.session != null);
    state.io = io;
    try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");
    try std.testing.expect(!state.workspace.worker.verified);
    try std.testing.expectEqual(@as(usize, 0), server.sync_calls.load(.acquire));

    // 2. Transient server logout failure must also preserve offline/unverified state and never start /sync.
    try clickSignOut(&tester);
    try settleRequest(&state, &tester);
    try std.testing.expect(state.session != null);
    try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");
    try std.testing.expect(tester.hasText("Sign out on this device"));
    try std.testing.expect(!state.workspace.worker.verified);
    try std.testing.expectEqual(@as(usize, 0), server.sync_calls.load(.acquire));

    // 3. Task-start failure on Sign out on this device must also preserve offline/unverified state.
    state.io = failing_io;
    try clickLocalSignOut(&tester);
    tester.settle(0.1);
    try std.testing.expect(state.pending == null);
    try std.testing.expect(state.session != null);
    state.io = io;
    try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");
    try std.testing.expect(!state.workspace.worker.verified);
    try std.testing.expectEqual(@as(usize, 0), server.sync_calls.load(.acquire));

    // 4. Retrying sync must run whoami first; mismatched device invalidates without ever calling /sync.
    const whoami_before_retry = server.whoami_calls.load(.acquire);
    server.mode.store(1, .release);
    try tester.clickText("Retry");
    try waitText(&state, &tester, session_mod.mismatched_session_message);
    try std.testing.expect(state.session == null);
    try std.testing.expect(server.whoami_calls.load(.acquire) > whoami_before_retry);
    try std.testing.expectEqual(@as(usize, 0), server.sync_calls.load(.acquire));
}

test "remembered local logout retains session when keyring clear fails and succeeds on retry" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/whoami")) {
                return .{ .status = "503 Service Unavailable", .body = "{}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                _ = s.sync_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"b1\"}" };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                return .{ .status = "503 Service Unavailable", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_local_retry",
    });
    defer seed_session.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &seed_session, null);

    var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");

    try clickSignOut(&tester);
    try settleRequest(&state, &tester);
    try std.testing.expect(tester.hasText("Sign out on this device"));

    fake.fail_clear = true;
    try clickLocalSignOut(&tester);
    try settleRequest(&state, &tester);
    try std.testing.expect(state.session != null);
    try std.testing.expect(state.logout_offline_failed);
    try std.testing.expect(fake.hasSaved(io));
    try std.testing.expect(tester.hasText("Sign out on this device"));
    try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");
    try std.testing.expect(!state.workspace.worker.verified);
    try std.testing.expectEqual(@as(usize, 0), server.sync_calls.load(.acquire));

    // Once clearing the keyring succeeds, retrying local sign-out completes cleanly.
    fake.fail_clear = false;
    try clickLocalSignOut(&tester);
    try settleRequest(&state, &tester);
    try std.testing.expect(state.session == null);
    try std.testing.expect(!fake.hasSaved(io));
    try std.testing.expect(tester.hasText("Sign in to Matrix"));
}

test "restoreSession clears only on InvalidPayload and never on OutOfMemory" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fake: SecretStore.Fake = .{ .allocator = a };
    defer fake.deinit();

    var seed_session = try auth.Session.init(a, .{
        .base_url = "https://matrix.example.org",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:example.org",
        .device_id = "DEV1",
        .access_token = "tok_oom",
        .refresh_token = "ref_oom",
    });
    defer seed_session.deinit(a);
    try session_mod.save(fake.store(), io, a, &seed_session, null);

    // Measure allocations used by store.load + session_mod.decode so we fail every single one.
    var probe = std.testing.FailingAllocator.init(a, .{});
    const probe_alloc = probe.allocator();
    const loaded = (try fake.store().load(io, probe_alloc)).found;
    defer session_mod.freeSecret(probe_alloc, loaded);
    var decoded = try session_mod.decode(probe_alloc, loaded);
    decoded.deinit(probe_alloc);
    const decode_alloc_count = probe.alloc_index;
    try std.testing.expect(decode_alloc_count > 1);

    for (0..decode_alloc_count) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        var others: session_mod.Accounts = .{};
        const result = Request.restoreSession(io, failing.allocator(), fake.store(), &others);
        switch (result) {
            .restored_store_error => {},
            .restored => |account| {
                var owned = account;
                owned.deinit(failing.allocator());
                return error.ExpectedStoreError;
            },
            else => return error.ExpectedStoreError,
        }
        try std.testing.expectEqual(@as(usize, 0), fake.clear_calls);
        try std.testing.expect(fake.hasSaved(io));
    }

    // Corrupt payload must still be cleared and reported as invalid.
    try fake.seed(io, "{}");
    var others: session_mod.Accounts = .{};
    const invalid = Request.restoreSession(io, a, fake.store(), &others);
    try std.testing.expect(invalid == .restored_invalid);
    try std.testing.expectEqual(@as(usize, 1), fake.clear_calls);
    try std.testing.expect(!fake.hasSaved(io));
}

fn findTestTxn(target: []const u8) ?[]const u8 {
    const marker = "/send/m.room.message/";
    const idx = std.mem.find(u8, target, marker) orelse return null;
    const raw = target[idx + marker.len ..];
    const q = std.mem.findScalar(u8, raw, '?') orelse raw.len;
    return if (q > 0) raw[0..q] else null;
}

test "per-room drafts survive switching rooms and are cleared on sign-out" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_draft\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{
                    .status = "200 OK",
                    .body = "{\"next_batch\":\"b1\",\"rooms\":{\"join\":{\"!a:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$a1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Alpha\"}}]}},\"!b:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$b1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Beta\"}}]}}}}}",
                };
            }
            if (findTestTxn(target) != null) {
                _ = s.send_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$nope\"}" };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                return .{ .status = "200 OK", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Alpha");
    try waitText(&state, &tester, "Beta");

    try tester.clickText("Alpha");
    tester.settle(0.1);
    try tester.clickText("Write a message");
    tester.typeText("Draft for Alpha");
    tester.settle(0.1);

    try tester.clickText("Beta");
    tester.settle(0.1);
    try std.testing.expect(!tester.hasText("Draft for Alpha"));
    try tester.clickText("Write a message");
    tester.typeText("Draft for Beta");
    tester.settle(0.1);

    try tester.clickText("Alpha");
    tester.settle(0.1);
    try std.testing.expect(tester.hasText("Draft for Alpha"));
    try std.testing.expect(!tester.hasText("Draft for Beta"));

    try tester.clickText("Beta");
    tester.settle(0.1);
    try std.testing.expect(tester.hasText("Draft for Beta"));
    try std.testing.expectEqual(@as(usize, 0), server.send_calls.load(.acquire));

    // Whitespace-only Enter/Send must be ignored without queuing or writing to SQLite.
    try tester.clickText("Alpha");
    tester.settle(0.1);
    state.workspace.draftFor("!a:matrix.test").?.set("   ");
    tester.settle(0.1);
    try tester.clickText("Send");
    tester.settle(0.2);
    try std.testing.expectEqual(@as(usize, 0), server.send_calls.load(.acquire));
    try std.testing.expect(!state.workspace.worker.hasPendingCommands());
    {
        const key = try Inbox.CacheKey.fromSession(root, &state.session.?);
        var db = try key.open(io);
        defer db.close();
        var rows = try db.outbox(gpa);
        defer rows.deinit();
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }

    const alpha_edit_id = state.workspace.draftFor("!a:matrix.test").?.last_id;
    try std.testing.expect(alpha_edit_id != 0);
    try std.testing.expect(tester.ctx.edits.contains(alpha_edit_id));

    try clickSignOut(&tester);
    try settleRequest(&state, &tester);
    try std.testing.expectEqual(@as(usize, 0), state.workspace.drafts.count());
    try std.testing.expect(!tester.ctx.edits.contains(alpha_edit_id));

    // Re-signing into the same room must not inherit prior composer undo history.
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Alpha");
    try tester.clickText("Alpha");
    tester.settle(0.1);
    try tester.clickText("Write a message");
    tester.settle(0.1);
    const new_alpha_edit_id = state.workspace.draftFor("!a:matrix.test").?.last_id;
    try std.testing.expect(new_alpha_edit_id != 0 and new_alpha_edit_id != alpha_edit_id);
    // Triggering Undo (Ctrl+Z / Cmd+Z) in the new session's composer must not resurrect the old draft.
    _ = tester.shortcut(.{ .key = 'z', .ctrl = true });
    _ = tester.shortcut(.{ .key = 'z', .cmd = true });
    tester.settle(0.1);
    try std.testing.expectEqualStrings("", state.workspace.draftFor("!a:matrix.test").?.text());
}

test "encrypted room hides composer and never sends plaintext" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_enc\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{
                    .status = "200 OK",
                    .body = "{\"next_batch\":\"b1\",\"rooms\":{\"join\":{\"!enc:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$n1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Secret room\"}},{\"type\":\"m.room.encryption\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$e1\",\"origin_server_ts\":1000,\"content\":{\"algorithm\":\"m.megolm.v1.aes-sha2\"}}]}}}}}",
                };
            }
            if (findTestTxn(target) != null) {
                _ = s.send_calls.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$bad\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Secret room");
    if (Inbox.Crypto.enabled) {
        // The lock says it, also to a screen reader, and the word is only the filter.
        try std.testing.expect(labelRect(&tester, "Encrypted", main_area) != null);
        try std.testing.expect(textRect(&tester, "Encrypted", main_area) == null);
        try std.testing.expect(tester.hasText("Write a message"));
        try tester.clickText("Write a message");
        tester.typeText("Top secret");
        try tester.clickText("Send");
        tester.settle(0.2);
    } else {
        try std.testing.expect(labelRect(&tester, "Encrypted", main_area) != null);
        try std.testing.expect(tester.hasText("Read only"));
        try std.testing.expect(tester.hasText("Encrypted rooms are read only until encryption is ready."));
        try std.testing.expect(!tester.hasText("Send"));
        try std.testing.expect(!tester.hasText("Write a message"));
    }
    try std.testing.expectEqual(@as(usize, 0), server.send_calls.load(.acquire));
}

test "UI send enqueues, sends, reconciles without duplicates, and handles failed dismiss" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Capture = struct {
        mutex: std.Io.Mutex = .init,
        txn_buf: [64]u8 = undefined,
        txn_len: usize = 0,
        sync_buf: [512]u8 = undefined,
        synced_echo: bool = false,
    };
    var cap: Capture = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(s.userdata.?));
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_ui_send\"}" };
            }
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (findTestTxn(target)) |txn| {
                _ = s.send_calls.fetchAdd(1, .monotonic);
                if (mode == 2) {
                    return .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"denied\"}" };
                }
                c.mutex.lockUncancelable(s.io);
                defer c.mutex.unlock(s.io);
                @memcpy(c.txn_buf[0..txn.len], txn);
                c.txn_len = txn.len;
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$ui_sent_1\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                c.mutex.lockUncancelable(s.io);
                defer c.mutex.unlock(s.io);
                if (c.txn_len > 0 and !c.synced_echo) {
                    c.synced_echo = true;
                    const out = std.fmt.bufPrint(&c.sync_buf, "{{\"next_batch\":\"b2\",\"rooms\":{{\"join\":{{\"!u:matrix.test\":{{\"timeline\":{{\"events\":[{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$ui_sent_1\",\"origin_server_ts\":3720000,\"unsigned\":{{\"transaction_id\":\"{s}\"}},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Hello UI\"}}}}]}}}}}}}}}}", .{c.txn_buf[0..c.txn_len]}) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
                    return .{ .status = "200 OK", .body = out };
                }
                return .{
                    .status = "200 OK",
                    .body = "{\"next_batch\":\"b1\",\"rooms\":{\"join\":{\"!u:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$u1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Chat\"}}]}}}}}",
                };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    state.workspace.customization.chat.clock.zone = .utc;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Chat");
    try std.testing.expect(!tester.hasText("Unencrypted") and labelRect(&tester, "Encrypted", main_area) == null);
    // The filter of the room list has that name, and no row may.
    for (tester.ctx.a11y_items.items) |item| try std.testing.expect(!std.mem.endsWith(u8, item.label, ", Encrypted"));

    // Send via composer + Send button -> reconciles with zero duplicate echoes.
    try tester.clickText("Write a message");
    tester.typeText("Hello UI");
    try tester.clickText("Send");
    try waitText(&state, &tester, "Hello UI");
    try waitText(&state, &tester, "01:02 UTC");
    state.workspace.customization.chat.clock.hours = .h12;
    tester.ctx.changed = true;
    tester.settle(0.1);
    try std.testing.expect(tester.hasText("1:02 AM UTC"));
    try std.testing.expectEqual(@as(usize, 1), state.workspace.reader.messages.items.len);
    try std.testing.expectEqual(Inbox.Delivery.synced, state.workspace.reader.messages.items[0].delivery);
    try std.testing.expectEqualStrings("", state.workspace.draftFor("!u:matrix.test").?.text());

    // Terminal failure shows Failed to send and Dismiss removes it.
    server.mode.store(2, .release);
    try tester.clickText("Write a message");
    tester.typeText("Will fail");
    tester.key(.enter);
    try waitText(&state, &tester, "Failed to send");
    try std.testing.expect(tester.hasText("Dismiss"));
    try tester.clickText("Dismiss");
    for (0..4000) |_| {
        tester.settle(0.05);
        if (!tester.hasText("Will fail")) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    try std.testing.expect(!tester.hasText("Will fail"));
}

test "storage failure preserves submitted draft text instead of discarding it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_store_fail\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                return .{
                    .status = "200 OK",
                    .body = "{\"next_batch\":\"b1\",\"rooms\":{\"join\":{\"!u:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$u1\",\"origin_server_ts\":1000,\"content\":{\"name\":\"StorageRoom\"}}]}}}}}",
                };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "StorageRoom");

    // Break data_root before submitting so SQLite open fails when the worker tries to persist the enqueue.
    state.data_root = "relative/invalid/path";
    try tester.clickText("Write a message");
    tester.typeText("Do not lose this draft");
    try tester.clickText("Send");
    try waitText(&state, &tester, "The local storage cannot be opened");
    try std.testing.expectEqualStrings("Do not lose this draft", state.workspace.draftFor("!u:matrix.test").?.text());
}

fn countTextNodes(tester: *ui.Tester, target: []const u8) usize {
    var count: usize = 0;
    for (tester.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, target)) {
            count += 1;
        },
        .icon, .image, .texture, .hole, .canvas, .none => {},
    };
    return count;
}

/// Whether the client has the batch that ended with this token. It cancels a running `/sync` when it has
/// something to send and asks again, so a server that answers only once loses the batch.
fn hasSynced(target: []const u8, comptime token: []const u8) bool {
    return std.mem.find(u8, target, "since=" ++ token) != null;
}

fn seedVariableHeightTimeline(io: std.Io, root: []const u8, s: *const auth.Session, room_id: []const u8, total: usize) !void {
    const key = try Inbox.CacheKey.fromSession(root, s);
    var db = try key.open(io);
    defer db.close();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"next_batch\":\"z4_1\",\"rooms\":{\"join\":{\"");
    try body.appendSlice(gpa, room_id);
    try body.appendSlice(gpa, "\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$z4n\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Timeline room\"}}]},\"unread_notifications\":{\"notification_count\":5,\"highlight_count\":2},\"timeline\":{\"events\":[");
    for (0..total) |i| {
        if (i > 0) try body.append(gpa, ',');
        const ts: u64 = 1_700_000_000_000 + @as(u64, i) * 60_000;
        const text = if (i % 3 == 0)
            try std.fmt.allocPrint(gpa, "Msg {d} — multiline sample line that wraps across several lines inside the timeline viewport to create realistic variable message height.", .{i})
        else
            try std.fmt.allocPrint(gpa, "Msg {d}", .{i});
        defer gpa.free(text);
        const sender = if (i % 2 == 0) "@alice:matrix.test" else "@bob:matrix.test";
        const ev = try std.fmt.allocPrint(gpa, "{{\"type\":\"m.room.message\",\"sender\":\"{s}\",\"event_id\":\"$z4_{d:0>3}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"{s}\"}}}}", .{ sender, i, ts, text });
        defer gpa.free(ev);
        try body.appendSlice(gpa, ev);
    }
    try body.appendSlice(gpa, "]}}}}}");

    var parsed = try matrix.sync.parseBatch(gpa, body.items);
    defer parsed.deinit();
    var store = matrix.SyncStore.init(gpa);
    defer store.deinit();
    var changes = try store.apply(null, &parsed.value);
    defer changes.deinit();
    try db.save(gpa, changes);
}

test "timeline groups adjacent messages within 5 minutes and shows UTC date dividers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(_: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_grp\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                // 2023-11-14T23:50:00Z (1699996200000) -> +2m grouped -> +10m (00:02 next day!) date divider + new group
                return .{
                    .status = "200 OK",
                    .body =
                    \\{"next_batch":"g1","rooms":{"join":{"!grp:matrix.test":{"state_after":{"events":[{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$gn","origin_server_ts":1000,"content":{"name":"Grouping"}}]},"unread_notifications":{"notification_count":3,"highlight_count":0},"timeline":{"events":[{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$g1","origin_server_ts":1700005800000,"content":{"msgtype":"m.text","body":"First"}},{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$g2","origin_server_ts":1700005920000,"content":{"msgtype":"m.text","body":"Grouped"}},{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$g3","origin_server_ts":1700006300000,"content":{"msgtype":"m.text","body":"After gap"}},{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$g4","origin_server_ts":1700006520000,"content":{"msgtype":"m.text","body":"Next day"}}]}}}}}
                    ,
                };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    state.workspace.customization.chat.clock.zone = .utc;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    // In the background, the open room stays unread.
    tester.ctx.input.window_active = false;
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Next day");

    // Non-highlight unread badge shows plain count `3`.
    try std.testing.expect(tester.hasText("3"));
    tester.ctx.input.window_active = true;
    // Nor is it read while the tray hides the window, whatever the system says.
    var app: nanoui.App = undefined;
    app.windows = .empty;
    var tray: Tray = .{ .app = &app, .io = io, .setup = &state.workspace.setup };
    state.tray = &tray;
    tester.settle(0.05);
    try std.testing.expect(tester.hasText("3"));
    try std.testing.expect(tester.ctx.input.window_active);
    state.tray = null;
    tester.settle(0.05);
    try std.testing.expect(!tester.hasText("3"));
    // Both UTC dates appear as dividers.
    try std.testing.expect(tester.hasText("14 November 2023 UTC"));
    try std.testing.expect(tester.hasText("15 November 2023 UTC"));
    // 4 messages from bob: $g1+$g2 grouped (1), $g3 >5m gap (2), $g4 next UTC day (3).
    try std.testing.expectEqual(@as(usize, 3), countTextNodes(&tester, "bob"));
}

test "timeline preserves scroll anchor on prepend and incoming sync, shows unread boundary and jump-to-latest, and clears on sign-out" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_z4\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                if (hasSynced(target, "z4_2")) return .{ .status = "200 OK", .body = "{\"next_batch\":\"z4_2\"}" };
                if (mode == 1) {
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"z4_2\",\"rooms\":{\"join\":{\"!scroll:matrix.test\":{\"timeline\":{\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$live_1\",\"origin_server_ts\":1700005000000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Incoming live 1\"}},{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$live_2\",\"origin_server_ts\":1700005060000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Incoming live 2\"}}]}}}}}",
                    };
                }
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"z4_1\"}" };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                return .{ .status = "200 OK", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);

    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_z4",
    });
    defer seed_session.deinit(gpa);
    try seedVariableHeightTimeline(io, root, &seed_session, "!scroll:matrix.test", 70);

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 600 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    // In the background, the open room stays unread.
    tester.ctx.input.window_active = false;
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Msg 68");

    // Highlight mention badge uses `@` text cue alongside count.
    try std.testing.expect(tester.hasText("@ 5"));
    tester.ctx.input.window_active = true;
    tester.settle(0.05);
    try std.testing.expect(!tester.hasText("@ 5"));

    const rs = state.workspace.room_states.getPtr("!scroll:matrix.test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    try std.testing.expect(scroll_id != 0);
    try std.testing.expect(state.workspace.reader.has_older);
    try std.testing.expect(ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(!tester.hasText("Jump to latest"));

    // Near the top, the older messages load by themselves, and the message there stays in place.
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, 0);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(tester.hasText("Jump to latest"));

    const anchor_before_prepend = tester.findText("Msg 20") orelse return error.TextNotFound;
    try std.testing.expect(anchor_before_prepend.y < box_rect.y + 120);
    // Not even one frame shows it elsewhere.
    var frames_after: usize = 0;
    for (0..2000) |_| {
        tester.frame();
        const now_at = tester.findText("Msg 20") orelse return error.TextNotFound;
        try std.testing.expect(@abs(now_at.y - anchor_before_prepend.y) <= 2.0);
        if (state.workspace.reader.messages.items.len == 70) frames_after += 1;
        if (frames_after == 10) break;
        try std.Io.sleep(io, .fromMilliseconds(3), .awake);
    } else return error.Timeout;
    tester.settle(0.2);
    try std.testing.expectEqual(@as(usize, 70), state.workspace.reader.messages.items.len);
    const anchor_after_prepend = tester.findText("Msg 20") orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after_prepend.y - anchor_before_prepend.y) <= 2.0);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    // Scroll into the middle of the timeline, then deliver 2 live synced messages.
    const mid = ui.scrollMax(&tester.ctx, scroll_id) * 0.5;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, mid);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    // Pick a message whose label is currently visible inside the viewport.
    var visible_label: ?[]const u8 = null;
    var visible_y: f32 = 0;
    var label_buf: [32]u8 = undefined;
    for (0..70) |i| {
        const lbl = try std.fmt.bufPrint(&label_buf, "Msg {d}", .{i});
        if (tester.findText(lbl)) |r| {
            if (r.y >= box_rect.y + 4 and r.y + r.h <= box_rect.y + box_rect.h - 4) {
                visible_label = try gpa.dupe(u8, lbl);
                visible_y = r.y;
                break;
            }
        }
    }
    const anchor_lbl = visible_label orelse return error.NoVisibleAnchor;
    defer gpa.free(anchor_lbl);

    server.mode.store(1, .release);
    for (0..4000) |_| {
        tester.settle(0.05);
        if (state.workspace.reader.messages.items.len == 72) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    tester.settle(0.2);
    try std.testing.expectEqual(@as(usize, 72), state.workspace.reader.messages.items.len);
    const anchor_after_live = tester.findText(anchor_lbl) orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after_live.y - visible_y) <= 2.0);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(rs.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));

    // Clicking Jump to latest scrolls to end and clears the unread boundary.
    try tester.clickText("Jump to latest (2 new)");
    tester.settle(0.2);
    try std.testing.expect(ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(!tester.hasText("New messages") and rs.rows.unreadRow() == null);
    try std.testing.expect(!tester.hasText("Jump to latest"));

    // Sign-out clears per-room timeline state and NanoUI scroll maps.
    try clickSignOut(&tester);
    try settleRequest(&state, &tester);
    try std.testing.expectEqual(@as(usize, 0), state.workspace.room_states.count());
    try std.testing.expect(!tester.ctx.scroll.contains(scroll_id));
}

test "timeline preserves scroll and unread across room switches, compact resize, own sends, and purges overscroll" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_sw\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                if (mode == 1 and !hasSynced(target, "sw_2")) {
                    // Deliver 1 own message (@alice) + 2 messages from @bob: only @bob's 2 count as unread.
                    return .{
                        .status = "200 OK",
                        .body = "{\"next_batch\":\"sw_2\",\"rooms\":{\"join\":{\"!rooma:matrix.test\":{\"timeline\":{\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$own_1\",\"origin_server_ts\":1700005000000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Own echo\"}},{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$bob_1\",\"origin_server_ts\":1700005060000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Bob new 1\"}},{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$bob_2\",\"origin_server_ts\":1700005120000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"Bob new 2\"}}]}}}}}",
                    };
                }
                if (mode == 1) {
                    // Hold steady as an idle long-poll after sw_2 so worker does not spin db.save
                    // while the test injects a Reader-only cache failure on room return.
                    for (0..1200) |_| {
                        if (s.stopping.load(.acquire) or s.mode.load(.acquire) != 1) break;
                        std.Io.sleep(s.io, .fromMilliseconds(50), .awake) catch break;
                    }
                    return .{ .status = "200 OK", .body = "{\"next_batch\":\"sw_2\"}" };
                }
                if (mode == 3) return .{ .status = "200 OK", .body = "{\"next_batch\":\"sw_2\"}" };
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"sw_1\"}" };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                return .{ .status = "200 OK", .body = "{}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_sw",
    });
    defer seed_session.deinit(gpa);

    // Seed Room A (40 messages) and Room B (3 messages) in one sync batch.
    {
        const key = try Inbox.CacheKey.fromSession(root, &seed_session);
        var db = try key.open(io);
        defer db.close();

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        try body.appendSlice(gpa, "{\"next_batch\":\"sw_1\",\"rooms\":{\"join\":{\"!rooma:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$an\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Room A\"}}]},\"timeline\":{\"events\":[");
        for (0..40) |i| {
            if (i > 0) try body.append(gpa, ',');
            const ts: u64 = 1_700_000_000_000 + @as(u64, i) * 60_000;
            const ev = try std.fmt.allocPrint(gpa, "{{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$ra_{d:0>2}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"RoomA msg {d}\"}}}}", .{ i, ts, i });
            defer gpa.free(ev);
            try body.appendSlice(gpa, ev);
        }
        try body.appendSlice(gpa, "]}},\"!roomb:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$bn\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Room B\"}}]},\"timeline\":{\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$rb_0\",\"origin_server_ts\":1700000100000,\"content\":{\"msgtype\":\"m.text\",\"body\":\"RoomB hello\"}}]}}}}}");
        var parsed = try matrix.sync.parseBatch(gpa, body.items);
        defer parsed.deinit();
        var store = matrix.SyncStore.init(gpa);
        defer store.deinit();
        var changes = try store.apply(null, &parsed.value);
        defer changes.deinit();
        try db.save(gpa, changes);
    }

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 500 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Room A");
    try waitText(&state, &tester, "Room B");
    // This section comes with the first sync and moves the rooms down, maybe during the click.
    try waitText(&state, &tester, "Direct messages");
    try tester.clickText("Room A");
    try waitText(&state, &tester, "RoomA msg 39");

    const rs_a = state.workspace.room_states.getPtr("!rooma:matrix.test") orelse return error.MissingRoomState;
    const scroll_id_a = rs_a.scroll_id;
    const mid = ui.scrollMax(&tester.ctx, scroll_id_a) * 0.4;
    ui.setScrollOffset(&tester.ctx, scroll_id_a, .y, mid);
    tester.settle(0.2);
    const saved_top = rs_a.list.top() orelse return error.NoVisibleAnchor;
    var saved_buf: [32]u8 = undefined;
    const saved_text = try std.fmt.bufPrint(&saved_buf, "RoomA msg {d}", .{saved_top});
    // From the top of the timeline, which a notice can move.
    const saved_y = (tester.findText(saved_text) orelse return error.TextNotFound).y - tester.ctx.rects.get(scroll_id_a).?.y;
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id_a));

    // Deliver 1 own message + 2 remote messages -> own message is excluded from unread count.
    server.mode.store(1, .release);
    for (0..4000) |_| {
        tester.settle(0.05);
        if (state.workspace.reader.messages.items.len == 43) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    tester.settle(0.2);
    try std.testing.expect(rs_a.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));

    // Resize into compact mode (< 700) and back (>= 700): scroll_id and reading state stay intact.
    state.workspace.show_room = true;
    tester.resize(620, 500);
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expectEqual(scroll_id_a, state.workspace.room_states.getPtr("!rooma:matrix.test").?.scroll_id);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id_a));
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));

    tester.resize(1040, 500);
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expectEqual(scroll_id_a, state.workspace.room_states.getPtr("!rooma:matrix.test").?.scroll_id);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id_a));

    // Switch to Room B, then let the first read back in Room A fail; Reload must restore
    // Room A's saved scroll offset and unread boundary intact.
    try waitText(&state, &tester, "Room B");
    try tester.clickText("Room B");
    try waitText(&state, &tester, "RoomB hello");
    try waitText(&state, &tester, "Room A");
    state.data_root = "relative/bad/path";
    try tester.clickText("Room A");
    try waitText(&state, &tester, "Could not refresh messages");
    state.data_root = root;
    try tester.clickText("Reload");
    try waitText(&state, &tester, saved_text);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id_a));
    try std.testing.expect(@abs((tester.findText(saved_text) orelse return error.TextNotFound).y - tester.ctx.rects.get(scroll_id_a).?.y - saved_y) <= 2.0);
    try std.testing.expect(rs_a.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));

    // Sign-out purges scroll + overscroll maps for all visited timeline and conversation-list IDs.
    var tracked_ids: std.ArrayList(u64) = .empty;
    defer tracked_ids.deinit(gpa);
    var seen_it = state.workspace.seen_scroll_ids.keyIterator();
    while (seen_it.next()) |id| try tracked_ids.append(gpa, id.*);
    var states = state.workspace.room_states.valueIterator();
    while (states.next()) |visited| try tracked_ids.append(gpa, visited.scroll_id);
    try std.testing.expect(tracked_ids.items.len >= 3);
    for (tracked_ids.items) |id| try tester.ctx.overscroll.put(tester.ctx.gpa, id, -12.0);
    // Release the single-threaded server's long-poll hold so sign-out risk checks and /logout can run.
    server.mode.store(3, .release);
    try clickSignOut(&tester);
    try settleRequest(&state, &tester);
    for (tracked_ids.items) |id| {
        try std.testing.expect(!tester.ctx.scroll.contains(id));
        try std.testing.expect(!tester.ctx.scroll_max.contains(id));
        try std.testing.expect(!tester.ctx.scroll_follow.contains(id));
        try std.testing.expect(!tester.ctx.scroll_seen.contains(id));
        try std.testing.expect(!tester.ctx.overscroll.contains(id));
    }
}

test "live sync burst of 55 messages keeps scrolled-up anchor without eviction and counts all 55" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Pre-build a 55-event live sync batch (> default 50-event window).
    var burst_json: std.ArrayList(u8) = .empty;
    defer burst_json.deinit(gpa);
    try burst_json.appendSlice(gpa, "{\"next_batch\":\"burst_2\",\"rooms\":{\"join\":{\"!burst:matrix.test\":{\"timeline\":{\"events\":[");
    for (0..55) |i| {
        if (i > 0) try burst_json.append(gpa, ',');
        const ts: u64 = 1_700_010_000_000 + @as(u64, i) * 60_000;
        const ev = try std.fmt.allocPrint(gpa, "{{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$burst_{d:0>3}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Burst {d}\"}}}}", .{ i, ts, i });
        defer gpa.free(ev);
        try burst_json.appendSlice(gpa, ev);
    }
    try burst_json.appendSlice(gpa, "]}}}}}");

    const BurstCtx = struct { body: []const u8 };
    var burst_ctx: BurstCtx = .{ .body = burst_json.items };

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const ctx: *const BurstCtx = @ptrCast(@alignCast(s.userdata.?));
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_burst\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                if (hasSynced(target, "burst_2")) return .{ .status = "200 OK", .body = "{\"next_batch\":\"burst_2\"}" };
                if (mode == 1) return .{ .status = "200 OK", .body = ctx.body };
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"z4_1\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &burst_ctx;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_burst",
    });
    defer seed_session.deinit(gpa);
    try seedVariableHeightTimeline(io, root, &seed_session, "!burst:matrix.test", 60);

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1040, .height = 500 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Msg 59");

    // Stay on default 50-event window (Msg 10..59) and scroll up to Msg 20.
    const rs = state.workspace.room_states.getPtr("!burst:matrix.test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    // Under the bar that loads older messages.
    rs.list.scrollToIndex(&tester.ctx, 1 + 10, 40);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    const anchor_before = tester.findText("Msg 20") orelse return error.TextNotFound;

    // Deliver 55 new messages (> 50-event default window); Msg 20 must remain visible and anchored.
    server.mode.store(1, .release);
    for (0..4000) |_| {
        tester.settle(0.05);
        if (state.workspace.reader.messages.items.len >= 100) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    tester.settle(0.2);
    const anchor_after = tester.findText("Msg 20") orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after.y - anchor_before.y) <= 2.0);
    try std.testing.expect(rs.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (55 new)"));
}

test "single wheel scroll in idle offline room immediately shows Jump to latest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    var seed_session = try auth.Session.init(gpa, .{
        .base_url = "https://127.0.0.1:1",
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_idle_wheel",
    });
    defer seed_session.deinit(gpa);
    try session_mod.save(fake.store(), io, gpa, &seed_session, null);
    try seedVariableHeightTimeline(io, root, &seed_session, "!offline:matrix.test", 40);

    var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 620, .height = 460 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Timeline room");
    try tester.clickText("Timeline room");
    try waitText(&state, &tester, "Msg 38");
    // The room shows before the connection fails.
    for (0..4000) |_| {
        if (state.workspace.worker.offline) break;
        tester.settle(0.05);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    tester.settle(0.3);

    // Confirm room is completely idle offline at the bottom without Jump to latest.
    try std.testing.expect(state.workspace.worker.offline);
    try std.testing.expect(!tester.hasText("Jump to latest"));
    const rs = state.workspace.room_states.getPtr("!offline:matrix.test") orelse return error.MissingRoomState;
    const box_rect = tester.ctx.rects.get(rs.scroll_id) orelse return error.MissingScrollRect;

    // A SINGLE wheel scroll up with NO follow-up settle() must show Jump to latest immediately.
    tester.scroll(box_rect.x + box_rect.w * 0.5, box_rect.y + box_rect.h * 0.5, 60);
    try std.testing.expect(tester.hasText("Jump to latest"));
}

test "outbox-only scrolled-up room counts all 55 arriving remote synced messages" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var burst_json: std.ArrayList(u8) = .empty;
    defer burst_json.deinit(gpa);
    try burst_json.appendSlice(gpa, "{\"next_batch\":\"ob_2\",\"rooms\":{\"join\":{\"!ob:matrix.test\":{\"timeline\":{\"events\":[");
    for (0..55) |i| {
        if (i > 0) try burst_json.append(gpa, ',');
        const ts: u64 = 1_700_020_000_000 + @as(u64, i) * 60_000;
        const ev = try std.fmt.allocPrint(gpa, "{{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$ob_{d:0>3}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Remote {d}\"}}}}", .{ i, ts, i });
        defer gpa.free(ev);
        try burst_json.appendSlice(gpa, ev);
    }
    try burst_json.appendSlice(gpa, "]}}}}}");

    var burst2_json: std.ArrayList(u8) = .empty;
    defer burst2_json.deinit(gpa);
    try burst2_json.appendSlice(gpa, "{\"next_batch\":\"ob_3\",\"rooms\":{\"join\":{\"!ob:matrix.test\":{\"timeline\":{\"events\":[");
    for (55..110) |i| {
        if (i > 55) try burst2_json.append(gpa, ',');
        const ts: u64 = 1_700_020_000_000 + @as(u64, i) * 60_000;
        const ev = try std.fmt.allocPrint(gpa, "{{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$ob_{d:0>3}\",\"origin_server_ts\":{d},\"content\":{{\"msgtype\":\"m.text\",\"body\":\"Remote {d}\"}}}}", .{ i, ts, i });
        defer gpa.free(ev);
        try burst2_json.appendSlice(gpa, ev);
    }
    try burst2_json.appendSlice(gpa, "]}}}}}");

    const BurstCtx = struct { body1: []const u8, body2: []const u8 };
    var burst_ctx: BurstCtx = .{ .body1 = burst_json.items, .body2 = burst2_json.items };

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            const ctx: *const BurstCtx = @ptrCast(@alignCast(s.userdata.?));
            const mode = s.mode.load(.acquire);
            if (std.mem.endsWith(u8, target, "/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_ob\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                if (hasSynced(target, "ob_3")) return .{ .status = "200 OK", .body = "{\"next_batch\":\"ob_3\"}" };
                if (hasSynced(target, "ob_2")) return .{ .status = "200 OK", .body = if (mode == 3) ctx.body2 else "{\"next_batch\":\"ob_2\"}" };
                return .{ .status = "200 OK", .body = if (mode == 1) ctx.body1 else "{\"next_batch\":\"ob_1\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &burst_ctx;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var seed_session = try auth.Session.init(gpa, .{
        .base_url = base_url,
        .scheme_policy = session_mod.scheme_policy,
        .user_id = "@alice:matrix.test",
        .device_id = "DEV1",
        .access_token = "tok_ob",
    });
    defer seed_session.deinit(gpa);

    // Seed room with zero synced timeline messages and 16 failed outbox entries so it scrolls.
    {
        const key = try Inbox.CacheKey.fromSession(root, &seed_session);
        var db = try key.open(io);
        defer db.close();
        var parsed = try matrix.sync.parseBatch(gpa, "{\"next_batch\":\"ob_1\",\"rooms\":{\"join\":{\"!ob:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$obn\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Outbox Room\"}}]}}}}}");
        defer parsed.deinit();
        var store = matrix.SyncStore.init(gpa);
        defer store.deinit();
        var changes = try store.apply(null, &parsed.value);
        defer changes.deinit();
        try db.save(gpa, changes);
        var txn_buf: [32]u8 = undefined;
        var body_buf: [32]u8 = undefined;
        for (0..16) |i| {
            const txn = try std.fmt.bufPrint(&txn_buf, "ob_txn_{d:0>2}", .{i});
            const msg = try std.fmt.bufPrint(&body_buf, "Echo {d}", .{i});
            _ = try db.enqueueOutbox(.{
                .room_id = "!ob:matrix.test",
                .transaction_id = txn,
                .body = msg,
            });
            try db.markOutboxFailed(txn);
        }
    }

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1040, .height = 500 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Echo 15");

    const rs = state.workspace.room_states.getPtr("!ob:matrix.test") orelse return error.MissingRoomState;
    ui.setScrollOffset(&tester.ctx, rs.scroll_id, .y, 0);
    tester.settle(0.2);
    try std.testing.expect(!rs.following);

    // Deliver 55 remote synced messages (> 50 default page): all 55 must be loaded and counted.
    server.mode.store(1, .release);
    for (0..4000) |_| {
        tester.settle(0.05);
        if (state.workspace.reader.messages.items.len >= 55) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    tester.settle(0.2);
    try std.testing.expect(rs.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (55 new)"));

    // Scroll onto a synced message from the first burst (setting `anchor_pos` while `last_seen_pos`
    // is still null), then deliver a second 55-message burst: all 110 must stay loaded and counted.
    const synced_pos = ui.scrollMax(&tester.ctx, rs.scroll_id) * 0.4;
    ui.setScrollOffset(&tester.ctx, rs.scroll_id, .y, synced_pos);
    tester.settle(0.2);
    try std.testing.expect(rs.pinnedMinPos() != null and rs.last_seen_pos == null);
    server.mode.store(3, .release);
    for (0..4000) |_| {
        tester.settle(0.05);
        if (state.workspace.reader.messages.items.len >= 110) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Jump to latest (110 new)"));
}

test "the filters of the room list turn on and off, from the rail too, and Clear filters restores the list" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);

    const listed = struct {
        fn is(t: *ui.Tester, text: []const u8) bool {
            const rect = textRect(t, text, 56) orelse return false;
            return rect.x < main_area;
        }
    }.is;
    // Each shows its own, and once more all of them.
    for ([_][]const u8{ "Unreads", "People", "Rooms", "Mentions" }, [_][]const u8{ "Morgan", "Morgan", "General", "Zatrix design" }, [_][]const u8{ "General", "General", "Morgan", "Morgan" }) |filter, there, gone| {
        try clickRect(&tester, labelRect(&tester, filter, 0));
        try std.testing.expect(listed(&tester, there) and !listed(&tester, gone));
        try clickRect(&tester, labelRect(&tester, filter, 0));
        try std.testing.expectEqual(.all, state.workspace.room_filter);
        try std.testing.expect(listed(&tester, there) and listed(&tester, gone));
    }

    // The rail has the same filter, and hiding the pills ends it.
    try clickRect(&tester, labelRect(&tester, "Direct messages", 0));
    try std.testing.expectEqual(.direct, state.workspace.room_filter);
    try std.testing.expect(!listed(&tester, "General"));
    try clickRect(&tester, labelRect(&tester, "Hide filters", 0));
    try std.testing.expect(labelRect(&tester, "People", 0) == null and listed(&tester, "General"));
    try clickRect(&tester, labelRect(&tester, "Show filters", 0));

    state.workspace.query.set("nonexistent-room");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("No matching rooms"));
    try tester.clickText("Clear filters");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("General"));
    try std.testing.expect(tester.hasText("Engineering"));
}

test "the spaces rail, space overview, media files, and connection views" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1120, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);

    // The rail goes to the open room of the Space, then to its page and back.
    try tester.clickText("ZC");
    tester.settle(0.2);
    try std.testing.expectEqual(.timeline, state.workspace.main_view);
    try std.testing.expect(!tester.hasText("Rooms in this Space"));
    try tester.clickText("ZC");
    tester.settle(0.2);
    try std.testing.expectEqual(.space_overview, state.workspace.main_view);
    try tester.clickText("ZC");
    tester.settle(0.2);
    try std.testing.expectEqual(.timeline, state.workspace.main_view);
    try clickRect(&tester, labelRect(&tester, "Space overview", 0));
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix Core"));
    try std.testing.expect(tester.hasText("Rooms in this Space"));
    try std.testing.expect(tester.hasText("Community"));
    try std.testing.expect(tester.hasText("Request to join"));

    // Back to timeline & open contextual side panel -> Threads + Media
    try clickRect(&tester, labelRect(&tester, "Back to timeline", main_area));
    tester.settle(0.2);
    try tester.clickText("Zatrix design");
    state.workspace.side_panel_open = true;
    state.workspace.side_panel_tab = .threads;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Thread in Zatrix design"));
    try std.testing.expect(tester.hasText("Morgan"));

    try tester.clickText("Files");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Shared media"));
    try std.testing.expect(tester.hasText("Shared files"));

    // The connection is a tab of the settings
    state.workspace.settings.is_open = true;
    state.workspace.settings.tab = .connection;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Connection"));
    try std.testing.expect(tester.hasText("Updating conversations"));
    try std.testing.expect(tester.hasText("Messages waiting to be sent (0)"));
    state.workspace.settings.is_open = false;

    // Home welcome view
    state.workspace.main_view = .home;
    tester.ctx.changed = true;
    tester.settle(0.2);
    // What names the user is first, and the counts of a Space are those of its rooms.
    try std.testing.expect(tester.hasText("Hi, alex") and tester.hasText("Waiting for you"));
    try std.testing.expect(tester.hasText("5 rooms of yours") and tester.hasText("@1"));

    state.workspace.overlay_query.set("left over");
    try tester.clickText("Go to a room or a person");
    tester.settle(0.2);
    try std.testing.expect(state.workspace.quick_switcher_open);
    try std.testing.expectEqualStrings("", state.workspace.overlay_query.text());
    state.workspace.quick_switcher_open = false;
    tester.ctx.changed = true;
    tester.settle(0.2);
    // A Space opens its first room, as on the rail, and its page is in the menu.
    tester.resize(1120, 1400);
    tester.settle(0.1);
    try tester.clickText("5 rooms of yours");
    tester.settle(0.2);
    try std.testing.expectEqual(.timeline, state.workspace.main_view);
    try std.testing.expectEqualStrings("core", state.workspace.space_id.?);
    try std.testing.expect(!tester.hasText("Rooms in this Space"));
}

test "the settings switches presets, customizes density and accent, and resets cleanly" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 1000 });
    defer tester.deinit();
    tester.settle(0.2);

    // Default Mono palette
    try std.testing.expect(tester.ctx.theme.dark);
    try std.testing.expectEqual(@as(u8, 0x0e), @as(u8, @intFromFloat(@round(tester.ctx.theme.background.r * 255))));

    // Open Settings via Ctrl+, shortcut
    _ = tester.shortcut(.{ .key = ',', .cmd = true });
    tester.settle(0.2);
    try std.testing.expect(state.workspace.settings.is_open);
    try std.testing.expect(tester.hasText("Settings / Appearance"));

    // Switch to Paper preset
    try tester.clickText("Paper");
    tester.settle(0.2);
    try std.testing.expect(!tester.ctx.theme.dark);
    try std.testing.expectEqual(@as(usize, 1), state.gallery.preset);

    // Switch to Cobalt preset and customize density & accent
    try tester.clickText("Cobalt");
    tester.settle(0.2);
    try std.testing.expect(tester.ctx.theme.dark);
    try std.testing.expectEqual(@as(usize, 2), state.gallery.preset);

    try tester.clickText("Compact");
    tester.settle(0.2);
    try std.testing.expectEqual(design.Density.compact, state.workspace.customization.density);
    try std.testing.expect(tester.hasText("Custom"));

    // Check Security & Shortcuts tabs
    try tester.clickText("Account");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Encryption"));
    try tester.clickText("Shortcuts");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Ctrl+Shift+P"));

    // Only the page of the appearance resets it, and it asks first. What other pages set stays.
    try std.testing.expect(!tester.hasText("Reset appearance…"));
    state.workspace.customization.chat.enter_sends = false;
    state.workspace.settings.notification_sounds = false;
    try tester.clickText("Appearance");
    tester.settle(0.2);
    try tester.clickText("Reset appearance…");
    tester.settle(0.2);
    _ = tester.shortcut(.{ .key = ui.Shortcut.escape });
    tester.settle(0.2);
    try std.testing.expect(state.workspace.settings.is_open and state.workspace.customization.isCustom());
    try tester.clickText("Reset appearance…");
    tester.settle(0.2);
    try tester.clickText("Reset");
    tester.settle(0.2);
    try std.testing.expect(!state.workspace.customization.chat.enter_sends and !state.workspace.settings.notification_sounds);
    try std.testing.expectEqual(@as(usize, 0), state.gallery.preset);
    try std.testing.expect(!state.workspace.customization.isCustom());
    try tester.clickText("Close");
    tester.settle(0.2);
    try std.testing.expect(!state.workspace.settings.is_open);
    try std.testing.expectEqual(.timeline, state.workspace.main_view);
}

test "the colors of a theme can be changed, saved, shared and imported" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    state.preview = true;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1200, .height = 1600 });
    defer tester.deinit();
    const Copied = struct {
        var bytes: [256]u8 = undefined;
        var len: usize = 0;
        fn write(_: ?*anyopaque, text: []const u8) void {
            len = @min(text.len, bytes.len);
            @memcpy(bytes[0..len], text[0..len]);
        }
    };
    tester.ctx.clipboard.write = Copied.write;
    state.workspace.settings.is_open = true;
    tester.settle(0.2);
    const custom = &state.workspace.customization;
    const settings = &state.workspace.settings;
    const before = design.presets[0].palette();

    const clickInSettings = struct {
        fn call(t: *ui.Tester, text: []const u8) !void {
            const mid = t.ctx.size.h / 2;
            for (0..8) |_| {
                const r = t.findText(text) orelse return error.TextNotFound;
                if (@abs(r.y - mid) <= 300) break;
                t.scroll(t.ctx.size.w * 0.6, mid, mid - r.y);
                t.settle(0.05);
            }
            try t.clickText(text);
            t.settle(0.2);
        }
    }.call;

    try clickInSettings(&tester, "Accent");
    const typeHex = struct {
        fn call(t: *ui.Tester, picker: *@TypeOf(settings.picker), text: []const u8) void {
            picker.text.set("");
            picker.text.focus();
            t.settle(0.2);
            t.typeText(text);
            t.key(.enter);
            t.settle(0.2);
        }
    }.call;
    typeHex(&tester, &settings.picker, "#2e");
    try std.testing.expect(tester.hasText("Write it like #2F6 or #2F6FED.") and custom.palette == null);
    typeHex(&tester, &settings.picker, "2e9e6b");
    var expected = before;
    expected.colors[@backingInt(design.Palette.Part.accent)] = 0x2e9e6b;
    try std.testing.expectEqual(expected, custom.palette.?);
    try std.testing.expectEqual(0x2e9e6b, design.Palette.toHex(tester.ctx.theme.accent));

    // Another theme does not take the color that is open, and the next one comes.
    const own = custom.palette.?;
    design.cycleTheme(&tester.ctx, &state.gallery.preset, custom);
    design.cycleTheme(&tester.ctx, &state.gallery.preset, custom);
    tester.settle(0.2);
    try std.testing.expect(custom.palette == null and state.gallery.preset == 1);
    try std.testing.expectEqual(design.Palette.toHex(design.presets[1].theme.accent), design.Palette.parseColor(settings.picker.text.text()).?);
    try clickInSettings(&tester, "Emerald");
    try std.testing.expect(custom.palette == null and custom.accent_swatch != 0);
    // An accent of one's own is chosen beside the ready-made ones, and one that hardly shows is said to.
    try clickInSettings(&tester, "Own color");
    try std.testing.expect(settings.part == null and !tester.hasText("The accent is hard to see on these backgrounds."));
    typeHex(&tester, &settings.picker, "#eee");
    try std.testing.expectEqual(0xeeeeee, custom.palette.?.colors[@backingInt(design.Palette.Part.accent)]);
    try std.testing.expect(tester.hasText("The accent is hard to see on these backgrounds."));
    try std.testing.expect(design.Palette.contrast(tester.ctx.theme.accent, tester.ctx.theme.accent_text) >= 4.5);
    state.gallery.preset = 0;
    custom.* = .{ .palette = own };
    tester.ctx.changed = true;
    tester.settle(0.2);

    try clickInSettings(&tester, "Save theme");
    try clickInSettings(&tester, "Save");
    try std.testing.expect(settings.themes.len == 0);
    settings.theme_input.set("Midnight");
    try clickInSettings(&tester, "Save");
    try std.testing.expectEqual(1, settings.themes.len);

    // The defaults are back, and the saved one stays.
    try clickInSettings(&tester, "Reset appearance…");
    try tester.clickText("Reset");
    tester.settle(0.2);
    try std.testing.expect(custom.palette == null and settings.themes.len == 1);
    try clickInSettings(&tester, "Midnight");
    try std.testing.expectEqual(expected, custom.palette.?);
    // The next theme is a preset again, starting with the one it was made from (via the user dock).
    try tester.clickText("Close");
    tester.settle(0.2);
    try clickRect(&tester, labelRect(&tester, "Next theme", 0));
    try std.testing.expect(custom.palette == null and state.gallery.preset == 0);
    try clickRect(&tester, labelRect(&tester, "Settings (Ctrl+,)", 0));

    for ([_][]const u8{ "Copy Midnight to share it", "Delete Midnight" }) |label| {
        const mid = tester.ctx.size.h / 2;
        for (0..8) |_| {
            const id = for (tester.ctx.a11y_items.items) |item| {
                if (std.mem.eql(u8, item.label, label)) break item.id;
            } else return error.NotFound;
            const box = tester.ctx.rects.get(id).?;
            if (@abs(box.y - mid) <= 300) break;
            tester.scroll(tester.ctx.size.w * 0.6, mid, mid - box.y);
            tester.settle(0.05);
        }
        const id = for (tester.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, label)) break item.id;
        } else return error.NotFound;
        const box = tester.ctx.rects.get(id).?;
        tester.click(box.x + box.w / 2, box.y + box.h / 2);
        tester.settle(0.2);
    }
    try std.testing.expectEqual(0, settings.themes.len);
    try clickInSettings(&tester, "Import theme");
    settings.theme_input.set("what?");
    try clickInSettings(&tester, "Import");
    try std.testing.expect(tester.hasText("This is not a theme. It has a name and seven colors."));
    settings.theme_input.set(Copied.bytes[0..Copied.len]);
    try clickInSettings(&tester, "Import");
    tester.settle(0.2);
    try std.testing.expectEqualStrings("Midnight", settings.themes.slice()[0].title());
    try std.testing.expectEqual(expected, custom.palette.?);
}

test "the compact window collapses rail and panels cleanly at 375px" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    state.workspace.side_panel_open = true;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 375, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);

    // Rail monogram & contextual side panel are collapsed below 780px
    try std.testing.expect(!tester.hasText("ZC"));
    try std.testing.expect(!tester.hasText("Details"));
    try std.testing.expect(tester.hasText("Direct messages"));

    // Settings renders cleanly at 375px with mobile category pills
    state.workspace.settings.is_open = true;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Appearance"));
    try std.testing.expect(tester.hasText("Account"));
    try tester.clickText("Close");
    tester.settle(0.2);
    try std.testing.expect(!state.workspace.settings.is_open);
    try std.testing.expectEqual(.timeline, state.workspace.main_view);

    // Quick switcher opens via Ctrl+K and closes via Escape
    _ = tester.shortcut(.{ .key = 'k', .cmd = true });
    tester.settle(0.2);
    try std.testing.expect(state.workspace.quick_switcher_open);
    try std.testing.expect(tester.hasText("Go to a room…"));
    _ = tester.shortcut(.{ .key = ui.Shortcut.escape });
    tester.settle(0.2);
    try std.testing.expect(!state.workspace.quick_switcher_open);
}

const header_menu = "More about this room";

fn headerEntry(tester: *ui.Tester, entry: []const u8) !void {
    try clickRect(tester, labelRect(tester, header_menu, 0));
    const rect = for (tester.ctx.a11y_items.items) |item| {
        if (std.mem.eql(u8, item.label, entry) and tester.ctx.wasFocusable(item.id)) break tester.ctx.rects.get(item.id);
    } else null;
    try clickRect(tester, rect);
}

test "the menu of the room header opens and closes the media panel" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1120, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    // The rail has none.
    try std.testing.expect(labelRect(&tester, header_menu, 0).?.x > main_area);
    try headerEntry(&tester, "Media and files");
    const heading = textRect(&tester, "Shared media", 0) orelse return error.MissingElement;
    try std.testing.expect(heading.x >= 1120 - design.space.thread_panel and heading.x < 1120 - design.space.side_panel);
    try std.testing.expect(tester.hasText("Preview mode. Sign in to send messages."));
    // From another tab it changes the tab, and only then it closes the panel.
    try headerEntry(&tester, "Threads");
    try std.testing.expect(!tester.hasText("Shared media"));
    try headerEntry(&tester, "Media and files");
    try std.testing.expect(tester.hasText("Shared media"));
    try headerEntry(&tester, "Media and files");
    try std.testing.expect(!tester.hasText("Shared media") and !state.workspace.side_panel_open);

    // From another screen, the command goes back to the conversation.
    state.workspace.main_view = .notifications;
    state.workspace.command_palette_open = true;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try tester.clickText("Media and files");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Shared media") and tester.hasText("Preview mode. Sign in to send messages."));
}

test "a compact window shows media on its own screen, which becomes the panel when it grows" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    state.workspace.show_room = true;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 375, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    const last = labelRect(&tester, "More about this room", 0) orelse return error.MissingElement;
    try std.testing.expect(last.x + last.w <= 375);
    try clickRect(&tester, labelRect(&tester, "Media and files", 0));
    try std.testing.expect(tester.hasText("Media and files in Zatrix design") and tester.hasText("Shared media"));
    try clickRect(&tester, labelRect(&tester, "Back", 0));
    try std.testing.expect(tester.hasText("Preview mode. Sign in to send messages.") and !tester.hasText("Shared media"));

    try clickRect(&tester, labelRect(&tester, "Media and files", 0));
    tester.resize(1120, 680);
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Shared media") and tester.hasText("Preview mode. Sign in to send messages."));
    try std.testing.expect(!tester.hasText("Media and files in Zatrix design"));
}

test "live session wires media, directory, E2EE status, and never leaks preview fixtures" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Handlers = struct {
        fn handle(_: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/_matrix/client/v3/login")) return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"access_token\":\"tok_live\",\"device_id\":\"LIVE_DEV\"}" };
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) return .{ .status = "200 OK", .body = "{\"next_batch\":\"live_1\",\"rooms\":{\"join\":{\"!live:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$ln\",\"origin_server_ts\":1000,\"content\":{\"name\":\"Live Room\"}}]},\"timeline\":{\"events\":[{\"type\":\"m.room.message\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$lm1\",\"origin_server_ts\":1700000100000,\"content\":{\"msgtype\":\"m.image\",\"body\":\"diagram.png\",\"url\":\"mxc://matrix.test/img1\",\"info\":{\"mimetype\":\"image/png\",\"size\":4096}}}]}}}}}" };
            return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not found\"}" };
        }
    };

    var server: session_mod.TestServer = undefined;
    try server.start(io, Handlers.handle);
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1120, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "diagram.png · 4 KB");

    // Side panel Members & Threads must not show preview fixtures in a real session.
    state.workspace.side_panel_open = true;
    state.workspace.side_panel_tab = .members;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(!tester.hasText("Morgan"));
    try std.testing.expect(tester.hasText("You (signed in)"));

    state.workspace.side_panel_tab = .threads;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("No threads yet"));
    try std.testing.expect(!tester.hasText("Morgan"));

    // The media panel must show the real cached room media, not sample PDFs.
    state.workspace.side_panel_tab = .files;
    tester.ctx.changed = true;
    try waitText(&state, &tester, "Shared media");
    try std.testing.expect(textRect(&tester, "diagram.png", 1120 - design.space.thread_panel) != null);
    try std.testing.expect(!tester.hasText("q4-roadmap-summary.pdf"));

    // Space/Room Directory shows live joined rooms and join/create controls, not sample Zatrix Core.
    state.workspace.main_view = .space_overview;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Rooms and Spaces"));
    try std.testing.expect(tester.hasText("Join a room"));
    try std.testing.expect(tester.hasText("Live Room"));
    try std.testing.expect(!tester.hasText("Zatrix Core"));

    // The encryption page of the settings reflects live E2EE capability.
    state.workspace.settings.is_open = true;
    state.workspace.settings.tab = .encryption;
    tester.ctx.changed = true;
    tester.settle(0.2);
    if (Inbox.Crypto.enabled) {
        try std.testing.expect(tester.hasText("Ready"));
    } else {
        try std.testing.expect(tester.hasText("Not in this build"));
    }
}

/// Where a small picture is drawn: in the viewer from its file, and elsewhere from its pixels.
fn pictureRect(tester: *ui.Tester, bytes: []const u8, viewer: bool) ?ui.Rect {
    const wanted = ui.decodeImage(gpa, bytes, 1024) catch return null;
    defer wanted.deinit(gpa);
    for (tester.ctx.nodes.items) |n| if (n.content == .image) switch (n.content.image.source) {
        .encoded => |file| if (viewer and std.mem.eql(u8, file, bytes)) return n.rect,
        .pixels => |p| if (!viewer and std.mem.eql(u8, p.bgra, wanted.bgra)) return n.rect,
        else => {},
    };
    return null;
}

/// The picture of the timeline opens over the window, zooms and moves there, and closes again.
fn viewPicture(state: *State, tester: *ui.Tester, key: []const u8, bytes: []const u8, width: f32, height: f32) !void {
    const viewer = &state.workspace.picture_viewer;
    const draft = state.workspace.draftFor("!plain:matrix.test").?;
    const small = pictureRect(tester, bytes, false).?;
    const middle: ui.Point = .{ .x = 520, .y = 384 };
    tester.click(small.x + 5, small.y + 5);
    tester.settle(0.2);
    try std.testing.expectEqualStrings(key, viewer.shown.?.key);
    try std.testing.expect(tester.hasText("100%"));
    // A small picture keeps its size, in the middle below the bar.
    var rect = pictureRect(tester, bytes, true).?;
    try std.testing.expectEqual(width, rect.w);
    try std.testing.expectApproxEqAbs(middle.x, rect.x + rect.w / 2, 1);
    try std.testing.expectApproxEqAbs(middle.y, rect.y + rect.h / 2, 1);

    // The wheel zooms, and does not scroll what is behind.
    tester.scroll(middle.x, middle.y, 96);
    rect = pictureRect(tester, bytes, true).?;
    try std.testing.expect(rect.w > width * 1.5 and rect.w < width * 1.7);
    try std.testing.expectApproxEqAbs(rect.w / rect.h, width / height, 0.1);
    tester.scroll(middle.x, middle.y, -960);
    try std.testing.expectEqual(1, viewer.zoom);
    tester.pinch(middle.x, middle.y, 2, 0, 0);
    try std.testing.expectEqual(2, viewer.zoom);

    // Keys zoom too, and never reach the message.
    tester.typeText("+0xy");
    tester.settle(0.1);
    try std.testing.expectEqual(1, viewer.zoom);
    try std.testing.expectEqualStrings("", draft.text());

    // A click zooms in where it is, and out again.
    tester.click(middle.x + 20, middle.y);
    try std.testing.expectEqual(2.5, viewer.zoom);
    tester.click(middle.x, middle.y);
    try std.testing.expectEqual(1, viewer.zoom);

    // What is larger than the window can be moved, up to its edge.
    tester.settle(0.1);
    for (0..3) |_| {
        try tester.clickText("Zoom in");
        tester.settle(0.1);
    }
    try std.testing.expectEqual(8, viewer.zoom);
    state.workspace.picture_viewer.zoom = 30;
    tester.ctx.changed = true;
    tester.settle(0.1);
    tester.drag(middle.x, middle.y, middle.x - 240, middle.y);
    try std.testing.expectApproxEqAbs(0.6, viewer.center.x, 0.001);
    try std.testing.expectEqual(30, viewer.zoom);
    tester.drag(100, middle.y, 1000, middle.y);
    tester.drag(100, middle.y, 1000, middle.y);
    tester.drag(100, middle.y, 1000, middle.y);
    try std.testing.expectApproxEqAbs(1040.0 / (30 * width) / 2.0, viewer.center.x, 0.001);

    // Neither Tab nor a dropped file reaches what is behind.
    for (0..20) |_| {
        tester.key(.tab);
        try std.testing.expect(tester.ctx.focus == 0 or tester.ctx.focus != draft.last_id);
    }
    tester.drop(middle.x, middle.y, &.{"file:///synthetic"}, "");
    try std.testing.expect(state.workspace.staged_attachment == null and state.workspace.staged_notice == null);

    // Escape closes only the viewer, and a click beside the picture does the same.
    _ = tester.shortcut(.{ .key = ui.Shortcut.escape });
    tester.settle(0.1);
    try std.testing.expect(viewer.shown == null);
    tester.click(small.x + 5, small.y + 5);
    tester.settle(0.1);
    try std.testing.expect(viewer.shown != null);
    tester.click(20, 700);
    tester.settle(0.1);
    try std.testing.expect(viewer.shown == null);

    // The second click of a double click belongs to the opening.
    tester.doubleClick(small.x + 5, small.y + 5);
    tester.settle(0.1);
    try std.testing.expect(viewer.shown != null and viewer.zoom == 1);
    _ = tester.shortcut(.{ .key = ui.Shortcut.escape });
    tester.settle(0.1);

    // It never outlives the room it was opened in, nor the bytes of the picture.
    tester.click(small.x + 5, small.y + 5);
    state.workspace.pending_select = try gpa.dupe(u8, "!enc:matrix.test");
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(viewer.shown == null);
    state.workspace.pending_select = try gpa.dupe(u8, "!plain:matrix.test");
    tester.ctx.changed = true;
    tester.settle(0.2);
}

test "Z7 media attachment staging, drag-and-drop, upload, cancel/retry, inline PNG preview, save, and sign-out wipe" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Wider than high, unlike what the event says below.
    const png_width = 80;
    const png_height = 40;
    var px: [png_width * png_height * 4]u8 = @splat(255);
    const png_bytes = try ui.png.encode(gpa, .{ .bytes = &px, .width = png_width, .height = png_height });
    defer gpa.free(png_bytes);

    const png_path = try std.fs.path.join(gpa, &.{ root, "sample.png" });
    defer gpa.free(png_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.png", .data = png_bytes });

    const saved_path = try std.fs.path.join(gpa, &.{ root, "downloaded.png" });
    defer gpa.free(saved_path);

    const Capture = struct {
        media_bytes: []const u8 = &.{},
        upload_count: std.atomic.Value(usize) = .init(0),
        download_count: std.atomic.Value(usize) = .init(0),
        hold_download: std.atomic.Value(bool) = .init(false),
        uploaded_buf: [16384]u8 = undefined,
        uploaded_len: usize = 0,
        event_sent: std.atomic.Value(bool) = .init(false),
        size_sent: std.atomic.Value(bool) = .init(false),
        mxc_url: []const u8 = "mxc://matrix.test/z7img",
        sync_buf: [1024]u8 = undefined,
    };
    var cap: Capture = .{ .media_bytes = png_bytes };

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, body: []const u8) session_mod.TestServer.Reply {
            const c: *Capture = @ptrCast(@alignCast(s.userdata.?));
            if (std.mem.endsWith(u8, target, "/_matrix/client/v3/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"access_token\":\"tok_z7\",\"device_id\":\"Z7_DEV\"}" };
            }
            if (std.mem.endsWith(u8, target, "/logout")) {
                return .{ .status = "200 OK", .body = "{}" };
            }
            if (std.mem.find(u8, target, "/_matrix/media/v3/config") != null or std.mem.find(u8, target, "/_matrix/client/v1/media/config") != null) {
                return .{ .status = "200 OK", .body = "{\"m.upload.size\":1048576}" };
            }
            if (std.mem.find(u8, target, "/_matrix/media/v3/upload") != null) {
                _ = c.upload_count.fetchAdd(1, .monotonic);
                const n = @min(body.len, c.uploaded_buf.len);
                @memcpy(c.uploaded_buf[0..n], body[0..n]);
                c.uploaded_len = n;
                return .{ .status = "200 OK", .body = "{\"content_uri\":\"mxc://matrix.test/z7img\"}" };
            }
            if (std.mem.find(u8, target, "/media/download/") != null) {
                _ = c.download_count.fetchAdd(1, .monotonic);
                while (c.hold_download.load(.acquire) and !s.stopping.load(.acquire)) {
                    std.Io.sleep(s.io, .fromMilliseconds(5), .awake) catch break;
                }
                return .{ .status = "200 OK", .content_type = "image/png", .body = c.media_bytes };
            }
            if (std.mem.endsWith(u8, target, "/state/m.room.encryption/")) {
                return .{ .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"not encrypted\"}" };
            }
            if (std.mem.find(u8, target, "/send/m.room.message/") != null) {
                c.size_sent.store(std.mem.find(u8, body, "\"w\":80") != null and std.mem.find(u8, body, "\"h\":40") != null, .release);
                c.event_sent.store(true, .release);
                return .{ .status = "200 OK", .body = "{\"event_id\":\"$img_ev1\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const sync_n = s.sync_calls.fetchAdd(1, .monotonic);
                if (sync_n == 0) {
                    return .{
                        .status = "200 OK",
                        .body =
                        \\{"next_batch":"z7_1","rooms":{"join":{"!plain:matrix.test":{"state_after":{"events":[{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n1","origin_server_ts":1000,"content":{"name":"Media Room"}}]}},"!enc:matrix.test":{"state_after":{"events":[{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$n2","origin_server_ts":1000,"content":{"name":"Secret Room"}},{"type":"m.room.encryption","state_key":"","sender":"@alice:matrix.test","event_id":"$e1","origin_server_ts":1001,"content":{"algorithm":"m.megolm.v1.aes-sha2"}}]}}}}}
                        ,
                    };
                }
                if (c.event_sent.load(.acquire)) {
                    c.event_sent.store(false, .release);
                    const out = std.fmt.bufPrint(&c.sync_buf, "{{\"next_batch\":\"z7_2\",\"rooms\":{{\"join\":{{\"!plain:matrix.test\":{{\"timeline\":{{\"events\":[{{\"type\":\"m.room.message\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$img_ev1\",\"origin_server_ts\":1700000200000,\"content\":{{\"msgtype\":\"m.image\",\"body\":\"Uploaded caption\",\"filename\":\"sample.png\",\"url\":\"{s}\",\"info\":{{\"mimetype\":\"image/png\",\"size\":{d},\"w\":2,\"h\":2}}}}}}]}}}}}}}}}}", .{ c.mxc_url, c.media_bytes.len }) catch return .{ .status = "500 Internal Server Error", .body = "{}" };
                    return .{ .status = "200 OK", .body = out };
                }
                for (0..40) |_| {
                    if (s.stopping.load(.acquire) or c.event_sent.load(.acquire)) break;
                    std.Io.sleep(s.io, .fromMilliseconds(10), .awake) catch break;
                }
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"z7_idle\"}" };
            }
            return .{ .status = "200 OK", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &cap;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    // The button is tried first.
    state.workspace.customization.chat.auto_pictures = false;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Media Room");

    // 1. Stage via drag-and-drop file:// URL (RFC 8089 form on both POSIX and Windows).
    const drop_url = blk: {
        const clean_path = if (std.mem.startsWith(u8, png_path, "\\\\?\\")) png_path[4..] else png_path;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(gpa);
        try buf.appendSlice(gpa, if (clean_path.len > 0 and clean_path[0] == '/') "file://" else "file:///");
        for (clean_path) |ch| {
            try buf.append(gpa, if (ch == '\\') '/' else ch);
        }
        break :blk try buf.toOwnedSlice(gpa);
    };
    defer gpa.free(drop_url);
    tester.drop(600, 360, &.{drop_url}, "");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("sample.png"));
    try std.testing.expect(tester.hasText("image"));
    for (0..4000) |_| {
        if (state.workspace.staged_attachment.?.width != null) break;
        tester.settle(0.05);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    // The size goes with the message, so others can keep room for the picture.
    try std.testing.expectEqual(@as(?u64, png_width), state.workspace.staged_attachment.?.width);
    try std.testing.expectEqual(@as(?u64, png_height), state.workspace.staged_attachment.?.height);
    try std.testing.expect(labelRect(&tester, "Remove", main_area) != null);

    // Remove button clears staged attachment.
    try clickRect(&tester, labelRect(&tester, "Remove", main_area));
    tester.settle(0.1);
    try std.testing.expect(state.workspace.staged_attachment == null);

    // 2. Stage via headless seam and verify encrypted-room refusal when crypto is disabled.
    try std.testing.expect(state.workspace.stageAttachment(io, png_path));
    if (!Inbox.Crypto.enabled) {
        const enc_room: Inbox.Room = .{ .id = "!enc:matrix.test", .title = "Secret Room", .encrypted = true };
        try std.testing.expect(state.workspace.sendStagedAttachment(enc_room, null) == null);
        try std.testing.expect(state.workspace.staged_notice != null);
        try std.testing.expect(std.mem.find(u8, state.workspace.staged_notice.?, "has no encryption") != null);
        try std.testing.expect(state.workspace.staged_attachment != null);
    }

    // 3. Send staged attachment with caption to plain room.
    const draft = state.workspace.draftFor("!plain:matrix.test") orelse return error.MissingDraft;
    draft.set("Uploaded caption");
    tester.ctx.changed = true;
    tester.settle(0.1);
    try tester.clickText("Send");
    // The notice belongs to the room, so another screen does not show it.
    const size = tester.ctx.size;
    tester.resize(700, size.h);
    state.workspace.main_view = .media_files;
    try waitText(&state, &tester, "File sent");
    state.workspace.main_view = .space_overview;
    tester.settle(0.05);
    try std.testing.expect(!tester.hasText("File sent"));
    tester.resize(size.w, size.h);
    state.workspace.main_view = .timeline;
    try waitText(&state, &tester, "Load preview");
    try std.testing.expectEqual(@as(usize, 1), cap.upload_count.load(.acquire));
    try std.testing.expect(cap.size_sent.load(.acquire));
    try std.testing.expectEqualSlices(u8, png_bytes, cap.uploaded_buf[0..cap.uploaded_len]);

    // 4. Hold download, trigger Load preview, cancel, then Retry to complete inline PNG rendering.
    cap.hold_download.store(true, .release);
    try tester.clickText("Load preview");
    try waitText(&state, &tester, "Cancel");
    try tester.clickText("Cancel");
    try waitText(&state, &tester, "Retry");
    cap.hold_download.store(false, .release);
    try tester.clickText("Retry");
    if (state.workspace.action_notice) |notice| try std.testing.expect(!notice.is_transfer);

    var saw_image = false;
    for (0..4000) |_| {
        tester.settle(0.05);
        for (tester.ctx.nodes.items) |n| {
            if (n.content == .image and n.rect.w == png_width and n.rect.h == png_height) {
                saw_image = true;
            }
        }
        if (state.workspace.image_cache.contains("mxc://matrix.test/z7img") and saw_image) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    try std.testing.expect(state.workspace.image_cache.contains("mxc://matrix.test/z7img"));
    try std.testing.expect(saw_image);
    try std.testing.expect(tester.hasText("Download finished"));
    try viewPicture(&state, &tester, "mxc://matrix.test/z7img", png_bytes, png_width, png_height);

    // 5. Save media via headless seam writes exact bytes to disk.
    const media_src = state.workspace.reader.messages.items[0].media.?.source;
    try std.testing.expect(state.workspace.requestSaveMedia(media_src, saved_path, "sample.png", true) != null);
    for (0..4000) |_| {
        tester.settle(0.05);
        if (tmp.dir.access(io, "downloaded.png", .{})) |_| break else |_| {}
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    const disk_bytes = try tmp.dir.readFileAlloc(io, "downloaded.png", gpa, .limited(16384));
    defer gpa.free(disk_bytes);
    try std.testing.expectEqualSlices(u8, png_bytes, disk_bytes);

    // A picture in view loads by itself if the user wants that, and says nothing.
    state.workspace.image_cache.clear();
    state.workspace.customization.chat.auto_pictures = true;
    for (0..4000) |_| {
        tester.ctx.changed = true;
        tester.settle(0.05);
        try std.testing.expect(!tester.hasText("Downloading…"));
        if (state.workspace.image_cache.contains("mxc://matrix.test/z7img")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expect(state.workspace.image_cache.contains("mxc://matrix.test/z7img"));
    state.workspace.settings.show_typing = false;

    // If the cache forgets it while it is in view, it does not load over and over.
    state.workspace.image_cache.clear();
    for (0..30) |_| {
        tester.ctx.changed = true;
        tester.settle(0.05);
        try std.testing.expectEqual(0, state.workspace.transfers.items.len);
    }
    try std.testing.expect(tester.hasText("Load preview"));
    // It does once it left the view.
    state.workspace.main_view = .notifications;
    tester.ctx.changed = true;
    tester.settle(0.1);
    state.workspace.main_view = .timeline;
    for (0..4000) |_| {
        tester.ctx.changed = true;
        tester.settle(0.05);
        if (state.workspace.image_cache.contains("mxc://matrix.test/z7img")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expect(state.workspace.image_cache.contains("mxc://matrix.test/z7img"));

    // 6. Sign out wipes image cache and transfer list.
    try clickSignOut(&tester);
    try settleRequest(&state, &tester);
    try std.testing.expectEqual(@as(usize, 0), state.workspace.image_cache.entries.count());
    try std.testing.expectEqual(@as(usize, 0), state.workspace.transfers.items.len);
    // What the user chose is not part of the account.
    try std.testing.expect(!state.workspace.settings.show_typing);
    try std.testing.expect(state.workspace.customization.chat.auto_pictures);

    // 7. A picture of the next session is not taken for one of the last, which NanoUI still has.
    const other_png = try ui.png.encode(gpa, .{ .bytes = px[0 .. 20 * 60 * 4], .width = 20, .height = 60 });
    defer gpa.free(other_png);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.png", .data = other_png });
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Media Room");
    try std.testing.expect(state.workspace.stageAttachment(io, png_path));
    tester.ctx.changed = true;
    tester.settle(0.1);
    for (0..4000) |_| {
        if (state.workspace.staged_attachment.?.width != null) break;
        tester.settle(0.05);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expectEqual(@as(?u64, 20), state.workspace.staged_attachment.?.width);
    try std.testing.expectEqual(@as(?u64, 60), state.workspace.staged_attachment.?.height);

    // 8. The preview of a converted picture is smaller than the file, whose size goes with the message.
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.webp", .data = @embedFile("testdata/picture.webp") });
    const webp_path = try std.fs.path.join(gpa, &.{ root, "sample.webp" });
    defer gpa.free(webp_path);
    try std.testing.expect(state.workspace.stageAttachment(io, webp_path));
    for (0..4000) |_| {
        tester.settle(0.05);
        if (state.workspace.staged_attachment.?.picture != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    tester.ctx.changed = true;
    tester.settle(0.1);
    const staged = state.workspace.staged_attachment.?;
    try std.testing.expect(staged.width.? > 1024 and staged.width.? == staged.height.? * 2);
}

test "Z7 live pinned messages, members, typing indicator, deduplicated read markers, and Details invite/leave" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Stats = struct {
        read_markers: std.atomic.Value(usize) = .init(0),
        typing_true: std.atomic.Value(usize) = .init(0),
        typing_false: std.atomic.Value(usize) = .init(0),
        invites: std.atomic.Value(usize) = .init(0),
        leaves: std.atomic.Value(usize) = .init(0),
    };
    var stats: Stats = .{};

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, body: []const u8) session_mod.TestServer.Reply {
            const st: *Stats = @ptrCast(@alignCast(s.userdata.?));
            if (std.mem.endsWith(u8, target, "/_matrix/client/v3/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"access_token\":\"tok_m6\",\"device_id\":\"M6_DEV\"}" };
            }
            if (std.mem.endsWith(u8, target, "/read_markers")) {
                _ = st.read_markers.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{}" };
            }
            if (std.mem.find(u8, target, "/typing/") != null) {
                if (std.mem.find(u8, body, "\"typing\":true") != null) {
                    _ = st.typing_true.fetchAdd(1, .monotonic);
                } else {
                    _ = st.typing_false.fetchAdd(1, .monotonic);
                }
                return .{ .status = "200 OK", .body = "{}" };
            }
            if (std.mem.endsWith(u8, target, "/invite")) {
                _ = st.invites.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{}" };
            }
            if (std.mem.endsWith(u8, target, "/leave")) {
                _ = st.leaves.fetchAdd(1, .monotonic);
                return .{ .status = "200 OK", .body = "{}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const n = s.sync_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    return .{
                        .status = "200 OK",
                        .body =
                        \\{"next_batch":"m6_1","rooms":{"join":{"!room:matrix.test":{"summary":{"m.joined_member_count":2},"state_after":{"events":[
                        \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$rn","origin_server_ts":1000,"content":{"name":"Team Room"}},
                        \\{"type":"m.room.member","state_key":"@alice:matrix.test","sender":"@alice:matrix.test","event_id":"$ma","origin_server_ts":1001,"content":{"membership":"join","displayname":"Alice"}},
                        \\{"type":"m.room.member","state_key":"@bob:matrix.test","sender":"@bob:matrix.test","event_id":"$mb","origin_server_ts":1002,"content":{"membership":"join","displayname":"Bob Builder"}},
                        \\{"type":"m.room.pinned_events","state_key":"","sender":"@alice:matrix.test","event_id":"$pe","origin_server_ts":1003,"content":{"pinned":["$p1"]}}
                        \\]},"timeline":{"events":[
                        \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$p1","origin_server_ts":1700000100000,"content":{"msgtype":"m.text","body":"Release checklist pinned"}}
                        \\]},"ephemeral":{"events":[{"type":"m.typing","content":{"user_ids":["@alice:matrix.test","@bob:matrix.test"]}}]}}}}}
                        ,
                    };
                }
                for (0..40) |_| {
                    if (s.stopping.load(.acquire)) break;
                    std.Io.sleep(s.io, .fromMilliseconds(10), .awake) catch break;
                }
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"m6_idle\"}" };
            }
            return .{ .status = "404 Not Found", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    server.userdata = &stats;

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1160, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Release checklist pinned");

    // Header shows live member count; typing line names Bob (excluding self).
    try std.testing.expect(tester.hasText("2 members"));
    try std.testing.expect(tester.hasText("Bob Builder is typing…"));

    // Read markers sent once per (room_id, event_id), not spammed every frame.
    for (0..4000) |_| {
        tester.settle(0.05);
        if (stats.read_markers.load(.acquire) >= 1) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    try std.testing.expectEqual(@as(usize, 1), stats.read_markers.load(.acquire));

    // Toggle show_typing off -> hides typing indicator and suppresses outgoing typing.
    state.workspace.settings.show_typing = false;
    tester.ctx.changed = true;
    tester.settle(0.1);
    try std.testing.expect(!tester.hasText("Bob Builder is typing…"));
    const draft = state.workspace.draftFor("!room:matrix.test") orelse return error.MissingDraft;
    draft.set("quiet");
    tester.ctx.changed = true;
    tester.settle(0.1);
    try std.testing.expectEqual(@as(usize, 0), stats.typing_true.load(.acquire));

    // Re-enable show_typing -> typing submits typing:true, clearing submits typing:false.
    state.workspace.settings.show_typing = true;
    draft.set("hello typing");
    tester.ctx.changed = true;
    for (0..4000) |_| {
        tester.settle(0.05);
        if (stats.typing_true.load(.acquire) >= 1) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    try std.testing.expectEqual(@as(usize, 1), stats.typing_true.load(.acquire));
    draft.set("");
    tester.ctx.changed = true;
    for (0..4000) |_| {
        tester.settle(0.05);
        if (stats.typing_false.load(.acquire) >= 1) break;
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    } else return error.Timeout;
    try std.testing.expectEqual(@as(usize, 1), stats.typing_false.load(.acquire));

    // Live Pinned tab displays resolved pinned message body.
    state.workspace.side_panel_open = true;
    state.workspace.side_panel_tab = .pinned;
    tester.ctx.changed = true;
    tester.settle(0.1);
    try std.testing.expect(tester.hasText("Release checklist pinned"));
    try std.testing.expect(!tester.hasText("Pinned in Zatrix design"));

    // Live Members tab shows joined member display name and self.
    state.workspace.side_panel_tab = .members;
    tester.ctx.changed = true;
    tester.settle(0.1);
    try std.testing.expect(tester.hasText("Bob Builder"));
    try std.testing.expect(tester.hasText("You (signed in)"));
    try std.testing.expect(!tester.hasText("Morgan"));

    // Details tab Invite and Leave room wire to worker actions with UI feedback.
    state.workspace.side_panel_tab = .details;
    tester.ctx.changed = true;
    tester.settle(0.1);
    state.workspace.invite_input.set("@carol:matrix.test");
    tester.ctx.changed = true;
    tester.settle(0.1);
    try tester.clickText("Invite");
    try waitText(&state, &tester, "Invitation sent");
    try std.testing.expectEqual(@as(usize, 1), stats.invites.load(.acquire));

    try tester.clickText("Leave room");
    // The room is gone at once, before the server answers.
    tester.settle(0.05);
    try std.testing.expect(tester.hasText("Your messages show here"));
    for (0..4000) |_| {
        tester.settle(0.05);
        if (stats.leaves.load(.acquire) > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expectEqual(@as(usize, 1), stats.leaves.load(.acquire));
}

test "M9 relations render edits, redactions, reactions, reply quotes, and interactive live ThreadView" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var server: session_mod.TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *session_mod.TestServer, target: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
            if (std.mem.endsWith(u8, target, "/_matrix/client/v3/login")) {
                return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"access_token\":\"tok_m9\",\"device_id\":\"M9_DEV\"}" };
            }
            if (std.mem.startsWith(u8, target, "/_matrix/client/v3/sync")) {
                const n = s.sync_calls.fetchAdd(1, .monotonic);
                if (n == 0) {
                    return .{
                        .status = "200 OK",
                        .body =
                        \\{"next_batch":"m9_1","rooms":{"join":{"!rel:matrix.test":{"state_after":{"events":[
                        \\{"type":"m.room.name","state_key":"","sender":"@alice:matrix.test","event_id":"$rn","origin_server_ts":1000,"content":{"name":"Design Sync"}}
                        \\]},"timeline":{"events":[
                        \\{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$m1","origin_server_ts":1700000100000,"content":{"msgtype":"m.text","body":"Original draft"}},
                        \\{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$e1","origin_server_ts":1700000110000,"content":{"msgtype":"m.text","body":"* Revised message","m.new_content":{"msgtype":"m.text","body":"Revised message"},"m.relates_to":{"rel_type":"m.replace","event_id":"$m1"}}},
                        \\{"type":"m.reaction","sender":"@alice:matrix.test","event_id":"$rx1","origin_server_ts":1700000115000,"content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$m1","key":"+1"}}},
                        \\{"type":"m.reaction","sender":"@bob:matrix.test","event_id":"$rx2","origin_server_ts":1700000116000,"content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$m1","key":"+1"}}},
                        \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$r1","origin_server_ts":1700000120000,"content":{"msgtype":"m.text","body":"Looks great","m.relates_to":{"m.in_reply_to":{"event_id":"$m1"}}}},
                        \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$m2","origin_server_ts":1700000130000,"content":{"msgtype":"m.text","body":"Oops secret"}},
                        \\{"type":"m.room.redaction","sender":"@bob:matrix.test","event_id":"$red1","origin_server_ts":1700000140000,"content":{"redacts":"$m2"}},
                        \\{"type":"m.room.message","sender":"@bob:matrix.test","event_id":"$t1","origin_server_ts":1700000150000,"content":{"msgtype":"m.text","body":"Thread detail one","m.relates_to":{"rel_type":"m.thread","event_id":"$m1","is_falling_back":true,"m.in_reply_to":{"event_id":"$m1"}}}},
                        \\{"type":"m.room.message","sender":"@alice:matrix.test","event_id":"$t2","origin_server_ts":1700000160000,"content":{"msgtype":"m.text","body":"Thread detail two","m.relates_to":{"rel_type":"m.thread","event_id":"$m1","is_falling_back":false,"m.in_reply_to":{"event_id":"$t1"}}}}
                        \\]}}}}}
                        ,
                    };
                }
                for (0..40) |_| {
                    if (s.stopping.load(.acquire)) break;
                    std.Io.sleep(s.io, .fromMilliseconds(10), .awake) catch break;
                }
                return .{ .status = "200 OK", .body = "{\"next_batch\":\"m9_idle\"}" };
            }
            return .{ .status = "200 OK", .body = "{}" };
        }
    }.handle);
    defer server.deinit();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.baseUrl(&url_buf);
    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, state.uiView(), .{ .width = 1160, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    state.server.set(base_url);
    state.user.set("alice");
    state.password.set("synthetic");
    try tester.clickText("Sign in");
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Revised message");

    // Main timeline renders edited body, (edited) marker, reaction pill, reply, redacted placeholder, and thread pill.
    try std.testing.expect(!tester.hasText("Original draft"));
    try std.testing.expect(!tester.hasText("Oops secret"));
    try std.testing.expect(tester.hasText("(edited)"));
    try std.testing.expect(tester.hasText("+1 2"));
    try std.testing.expect(tester.hasText("Looks great"));
    try std.testing.expect(tester.hasText("Message deleted"));
    try std.testing.expect(tester.hasText("2 replies"));
    // Thread replies stay hidden from the main timeline when the root is loaded.
    try std.testing.expect(!tester.hasText("Thread detail one"));

    // Clicking "2 replies" opens the live ThreadView side panel with root and replies.
    try tester.clickText("2 replies");
    tester.settle(0.1);
    try std.testing.expect(state.workspace.side_panel_open);
    try std.testing.expectEqual(@as(@TypeOf(state.workspace.side_panel_tab), .threads), state.workspace.side_panel_tab);
    try std.testing.expect(tester.hasText("Thread detail one"));
    try std.testing.expect(tester.hasText("Thread detail two"));

    // Returning to thread list clears active_thread_root and shows the room thread summary card.
    try tester.clickText("All threads");
    tester.settle(0.1);
    try std.testing.expect(tester.hasText("Open thread"));
}

/// A homeserver with one joined room and one invite, whose membership the test controls.
const InviteHub = struct {
    server: session_mod.TestServer = undefined,
    membership: std.atomic.Value(Membership) = .init(.invite),
    hold: std.atomic.Value(bool) = .init(false),
    reject: std.atomic.Value(bool) = .init(false),
    down: std.atomic.Value(bool) = .init(false),
    joins: std.atomic.Value(usize) = .init(0),
    leaves: std.atomic.Value(usize) = .init(0),
    /// Receipts, read markers and media requests.
    reads: std.atomic.Value(usize) = .init(0),
    url: [64]u8 = undefined,
    body: [2048]u8 = undefined,

    const Membership = enum(u8) { invite, join, leave };
    const inviter = "@a-very-long-inviter-localpart-that-cannot-fit-in-the-sidebar:matrix.test";

    fn start(self: *InviteHub) !void {
        try self.server.start(std.testing.io, unused);
        self.server.request_handler = handle;
        self.server.userdata = self;
    }

    fn unused(_: *session_mod.TestServer, _: []const u8, _: []const u8, _: []const u8) session_mod.TestServer.Reply {
        unreachable;
    }

    fn handle(server: *session_mod.TestServer, request: session_mod.TestServer.Request) session_mod.TestServer.Reply {
        const self: *InviteHub = @ptrCast(@alignCast(server.userdata.?));
        const target = request.target;
        if (std.mem.endsWith(u8, target, "/login")) return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_invite\"}" };
        if (self.down.load(.acquire)) return .{ .status = "503 Service Unavailable", .body = "{}" };
        if (std.mem.find(u8, target, "/sync") != null) return .{ .status = "200 OK", .body = self.sync() };
        const is_join = std.mem.find(u8, target, "/join/") != null;
        if (is_join or std.mem.endsWith(u8, target, "/leave")) {
            _ = (if (is_join) &self.joins else &self.leaves).fetchAdd(1, .monotonic);
            while (self.hold.load(.acquire)) std.Io.sleep(server.io, .fromMilliseconds(5), .awake) catch break;
            if (self.reject.load(.acquire)) return .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
            self.membership.store(if (is_join) .join else .leave, .release);
            return .{ .status = "200 OK", .body = if (is_join) "{\"room_id\":\"!new:matrix.test\"}" else "{}" };
        }
        if (std.mem.find(u8, target, "!new") != null or std.mem.find(u8, target, "%21new") != null or std.mem.find(u8, target, "/media/") != null) {
            if (self.membership.load(.acquire) == .invite) _ = self.reads.fetchAdd(1, .monotonic);
        }
        return .{ .status = "404 Not Found", .body = "{}" };
    }

    fn sync(self: *InviteHub) []const u8 {
        const joined = "\"!old:matrix.test\":{\"state_after\":{\"events\":[{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"@alice:matrix.test\",\"event_id\":\"$o\",\"origin_server_ts\":1,\"content\":{\"name\":\"Old room\"}}]}}";
        const name = "{\"type\":\"m.room.name\",\"state_key\":\"\",\"sender\":\"" ++ inviter ++ "\",\"event_id\":\"$n\",\"origin_server_ts\":1,\"content\":{\"name\":\"Secret plans\"}}";
        const member = "{\"type\":\"m.room.member\",\"state_key\":\"@alice:matrix.test\",\"sender\":\"" ++ inviter ++ "\",\"content\":{\"membership\":\"invite\"}}";
        const rest = switch (self.membership.load(.acquire)) {
            .invite => "},\"invite\":{\"!new:matrix.test\":{\"invite_state\":{\"events\":[" ++ name ++ "," ++ member ++ "]}}}",
            .join => ",\"!new:matrix.test\":{\"state_after\":{\"events\":[" ++ name ++ "]}}}",
            .leave => "},\"leave\":{\"!new:matrix.test\":{}}",
        };
        return std.fmt.bufPrint(&self.body, "{{\"next_batch\":\"b1\",\"rooms\":{{\"join\":{{{s}{s}}}}}", .{ joined, rest }) catch unreachable;
    }

    fn signIn(self: *InviteHub, state: *State, tester: *ui.Tester) !void {
        try settleRequest(state, tester);
        state.server.set(try self.server.baseUrl(&self.url));
        state.user.set("alice");
        state.password.set("synthetic");
        try tester.clickText("Sign in");
        try settleRequest(state, tester);
        try waitText(state, tester, "Old room");
    }
};

fn waitGone(state: *State, tester: *ui.Tester, text: []const u8) !void {
    for (0..4000) |_| {
        tester.settle(0.05);
        if (!tester.hasText(text)) return;
        try std.Io.sleep(state.io, .fromMilliseconds(15), .awake);
    }
    return error.TextTimeout;
}

fn waitCount(state: *State, tester: *ui.Tester, count: *std.atomic.Value(usize), expected: usize) !void {
    for (0..4000) |_| {
        tester.settle(0.05);
        if (count.load(.acquire) >= expected) return;
        try std.Io.sleep(state.io, .fromMilliseconds(15), .awake);
    }
    return error.RequestTimeout;
}

test "an invite shows its inviter without the server, and Accept joins once and opens the room" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var hub: InviteHub = .{};
    try hub.start();
    defer hub.server.deinit();

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try hub.signIn(&state, &tester);

    try waitText(&state, &tester, "Invites");
    try std.testing.expect(tester.hasText("Secret plans"));
    // The whole name wraps inside the sidebar instead of being cut.
    try std.testing.expect(!tester.hasText(InviteHub.inviter));
    const id = tester.findText(design.localpart(InviteHub.inviter)) orelse return error.TextNotFound;
    const list = tester.findText("Old room") orelse return error.TextNotFound;
    try std.testing.expect(id.x + id.w < list.x + 280);

    hub.hold.store(true, .release);
    try tester.clickText("Accept");
    try waitCount(&state, &tester, &hub.joins, 1);
    try tester.clickText("Accept");
    try tester.clickText("Decline");
    tester.settle(0.2);
    hub.hold.store(false, .release);

    try waitGone(&state, &tester, "Invites");
    try std.testing.expectEqualStrings("!new:matrix.test", state.workspace.selected.?);
    try std.testing.expectEqual(@as(usize, 1), hub.joins.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), hub.leaves.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), hub.reads.load(.acquire));
}

test "a failed Decline shows a notice and can be repeated until the invite is gone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var hub: InviteHub = .{};
    try hub.start();
    defer hub.server.deinit();

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try hub.signIn(&state, &tester);
    try waitText(&state, &tester, "Invites");

    hub.reject.store(true, .release);
    try tester.clickText("Decline");
    try waitText(&state, &tester, "Action failed: not allowed");
    try std.testing.expect(tester.hasText("Secret plans"));

    hub.reject.store(false, .release);
    try tester.clickText("Decline");
    try waitGone(&state, &tester, "Invites");
    try std.testing.expect(!tester.hasText("Secret plans"));
    try std.testing.expectEqual(@as(usize, 2), hub.leaves.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), hub.joins.load(.acquire));
}

test "a withdrawn invite disappears" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var hub: InviteHub = .{};
    try hub.start();
    defer hub.server.deinit();

    var state: State = .{ .io = io, .data_root = root };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try hub.signIn(&state, &tester);
    try waitText(&state, &tester, "Invites");

    hub.membership.store(.leave, .release);
    try waitGone(&state, &tester, "Invites");
    try std.testing.expect(!tester.hasText("Secret plans"));
}

test "a cached invite shows after an offline restart, where Accept fails like other room actions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var hub: InviteHub = .{};
    try hub.start();
    defer hub.server.deinit();
    var fake: SecretStore.Fake = .{};
    defer fake.deinit();

    {
        var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
        defer state.deinit();
        var tester: ui.Tester = undefined;
        try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
        defer tester.deinit();
        try settleRequest(&state, &tester);
        try tester.clickText("Remember this device");
        try hub.signIn(&state, &tester);
        try waitText(&state, &tester, "Invites");
    }

    hub.down.store(true, .release);
    var state: State = .{ .io = io, .data_root = root, .secret_store = fake.store() };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    try settleRequest(&state, &tester);
    try waitText(&state, &tester, "Offline. Rooms show what is stored on this device.");
    try waitText(&state, &tester, "Secret plans");
    try tester.clickText("Accept");
    try waitText(&state, &tester, "Action failed: you are offline");
    try std.testing.expectEqual(@as(usize, 0), hub.joins.load(.acquire));
}

/// A homeserver with a Space "Acme" that nests "Team" (which lists Acme again), and a directory.
const SpaceHub = struct {
    server: session_mod.TestServer = undefined,
    url: [64]u8 = undefined,
    body: [8192]u8 = undefined,
    mutex: std.Io.Mutex = .init,
    log: [8192]u8 = undefined,
    log_len: usize = 0,
    left: std.atomic.Value(bool) = .init(false),
    refuse: std.atomic.Value(bool) = .init(false),
    fail: std.atomic.Value(bool) = .init(false),
    hold: std.atomic.Value(bool) = .init(false),
    listings: std.atomic.Value(usize) = .init(0),

    fn start(self: *SpaceHub) !void {
        try self.server.start(std.testing.io, InviteHub.unused);
        self.server.request_handler = handle;
        self.server.userdata = self;
    }

    fn event(comptime kind: []const u8, comptime key: []const u8, comptime content: []const u8) []const u8 {
        return "{\"type\":\"" ++ kind ++ "\",\"state_key\":\"" ++ key ++ "\",\"sender\":\"@bob:matrix.test\",\"event_id\":\"$e\",\"origin_server_ts\":1,\"content\":" ++ content ++ "}";
    }

    fn room(comptime name: []const u8) []const u8 {
        return "{\"state_after\":{\"events\":[" ++ event("m.room.name", "", "{\"name\":\"" ++ name ++ "\"}") ++ "]}}";
    }

    fn space(comptime name: []const u8, comptime first: []const u8, comptime second: []const u8) []const u8 {
        const via = "{\"via\":[\"matrix.test\"]}";
        return "{\"state_after\":{\"events\":[" ++ event("m.room.name", "", "{\"name\":\"" ++ name ++ "\"}") ++ "," ++
            event("m.room.create", "", "{\"type\":\"m.space\",\"room_version\":\"11\"}") ++ "," ++
            event("m.space.child", first, via) ++ "," ++ event("m.space.child", second, via) ++ "]}}";
    }

    fn summary(comptime id: []const u8, comptime name: []const u8, comptime extra: []const u8) []const u8 {
        return "{\"room_id\":\"" ++ id ++ "\",\"name\":\"" ++ name ++ "\",\"num_joined_members\":4,\"world_readable\":false,\"guest_can_join\":false,\"children_state\":[]" ++ extra ++ "}";
    }

    fn sync(self: *SpaceHub) []const u8 {
        const rooms = comptime "\"!general:matrix.test\":" ++ room("General") ++ ",\"!deep:matrix.test\":" ++ room("Deep") ++
            ",\"!loose:matrix.test\":" ++ room("Loose") ++
            ",\"!team:matrix.test\":" ++ space("Team", "!acme:matrix.test", "!deep:matrix.test");
        const acme = comptime ",\"!acme:matrix.test\":" ++ space("Acme", "!general:matrix.test", "!team:matrix.test");
        const left = self.left.load(.acquire);
        const invites = comptime "\"!club:matrix.test\":{\"invite_state\":{\"events\":[" ++ event("m.room.create", "", "{\"type\":\"m.space\"}") ++ "]}}," ++
            "\"!dm:matrix.test\":{\"invite_state\":{\"events\":[" ++ event("m.room.member", "@alice:matrix.test", "{\"membership\":\"invite\",\"is_direct\":true}") ++ "]}}";
        return std.fmt.bufPrint(&self.body, "{{\"next_batch\":\"b1\",\"rooms\":{{\"invite\":{{{s}}},\"join\":{{{s}{s}}},\"leave\":{{{s}}}}}}}", .{
            invites,
            rooms,
            if (left) "" else acme,
            if (left) "\"!acme:matrix.test\":{}" else "",
        }) catch unreachable;
    }

    const first_page = "{\"rooms\":[" ++
        summary("!acme:matrix.test", "Acme", ",\"room_type\":\"m.space\"") ++ "," ++
        summary("!general:matrix.test", "General", "") ++ "," ++
        summary("!lab:via.test", "Open lab", ",\"topic\":\"first line\\nsecond line\"") ++ "," ++
        summary("!knock:matrix.test", "Knock room", ",\"join_rule\":\"knock\"") ++ "," ++
        summary("!closed:matrix.test", "Closed room", ",\"join_rule\":\"invite\"") ++
        "],\"next_batch\":\"h2\"}";

    fn handle(server: *session_mod.TestServer, request: session_mod.TestServer.Request) session_mod.TestServer.Reply {
        const self: *SpaceHub = @ptrCast(@alignCast(server.userdata.?));
        const target = request.target;
        const has = struct {
            fn f(haystack: []const u8, needle: []const u8) bool {
                return std.mem.find(u8, haystack, needle) != null;
            }
        }.f;
        if (std.mem.endsWith(u8, target, "/login")) return .{ .status = "200 OK", .body = "{\"flows\":[{\"type\":\"m.login.password\"}],\"user_id\":\"@alice:matrix.test\",\"device_id\":\"DEV1\",\"access_token\":\"tok_space\"}" };
        if (has(target, "/sync")) return .{ .status = "200 OK", .body = self.sync() };
        if (std.mem.endsWith(u8, target, "/logout")) return .{ .status = "200 OK", .body = "{}" };
        const hierarchy = has(target, "/hierarchy");
        const directory = has(target, "/publicRooms");
        const joins = has(target, "/join/") or has(target, "/knock/") or std.mem.endsWith(u8, target, "/createRoom");
        if (!hierarchy and !directory and !joins) return .{ .status = "404 Not Found", .body = "{}" };
        self.record(target, request.body);
        if (joins and self.refuse.load(.acquire)) return .{ .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
        if (joins) return .{ .status = "200 OK", .body = "{\"room_id\":\"!lab:via.test\"}" };
        _ = self.listings.fetchAdd(1, .monotonic);
        while (self.hold.load(.acquire)) std.Io.sleep(server.io, .fromMilliseconds(5), .awake) catch break;
        if (self.fail.load(.acquire)) return .{ .status = "500 Internal Server Error", .body = "{}" };
        if (directory) {
            if (has(request.body, "\"since\":\"p2\"")) return .{ .status = "200 OK", .body = comptime ("{\"chunk\":[" ++ summary("!p:other.test", "Second public", "") ++ "]}") };
            return .{ .status = "200 OK", .body = comptime ("{\"chunk\":[" ++ summary("!z:other.test", "Zig public", "") ++ "],\"next_batch\":\"p2\"}") };
        }
        if (has(target, "from=h2")) return .{ .status = "200 OK", .body = "{\"rooms\":[],\"next_batch\":\"h3\"}" };
        if (has(target, "from=h3")) return .{ .status = "200 OK", .body = comptime ("{\"rooms\":[" ++ summary("!late:matrix.test", "Later room", "") ++ "]}") };
        // The via of "Open lab" is named by a link of its parent.
        return .{ .status = "200 OK", .body = comptime blk: {
            const link = "\"children_state\":[{\"type\":\"m.space.child\",\"state_key\":\"!lab:via.test\",\"sender\":\"@bob:matrix.test\",\"origin_server_ts\":1,\"content\":{\"via\":[\"via.test\"]}}]";
            const at = std.mem.find(u8, first_page, "\"children_state\":[]").?;
            break :blk first_page[0..at] ++ link ++ first_page[at + "\"children_state\":[]".len ..];
        } };
    }

    fn record(self: *SpaceHub, target: []const u8, body: []const u8) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        const line = std.fmt.bufPrint(self.log[self.log_len..], "{s} {s}\n", .{ target, body }) catch return;
        self.log_len += line.len;
    }

    fn saw(self: *SpaceHub, needle: []const u8) bool {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        return std.mem.find(u8, self.log[0..self.log_len], needle) != null;
    }
};

const SpaceUi = struct {
    hub: SpaceHub = .{},
    tmp: std.testing.TmpDir = undefined,
    root: [:0]u8 = undefined,
    state: State = undefined,
    tester: ui.Tester = undefined,

    fn start(self: *SpaceUi) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.hub = .{};
        try self.hub.start();
        self.state = .{ .io = io, .data_root = self.root };
        try self.tester.init(std.testing.allocator, .init(&self.state, State.view), .{ .width = 1040, .height = 720 });
        try settleRequest(&self.state, &self.tester);
        self.state.server.set(try self.hub.server.baseUrl(&self.hub.url));
        self.state.user.set("alice");
        self.state.password.set("synthetic");
        try self.tester.clickText("Sign in");
        try settleRequest(&self.state, &self.tester);
        try self.wait("Loose");
    }

    fn deinit(self: *SpaceUi) void {
        self.hub.hold.store(false, .release);
        self.tester.deinit();
        self.state.deinit();
        self.hub.server.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn wait(self: *SpaceUi, text: []const u8) !void {
        try waitText(&self.state, &self.tester, text);
    }

    fn click(self: *SpaceUi, text: []const u8) !void {
        try self.wait(text);
        try self.tester.clickText(text);
        self.tester.settle(0.05);
    }

    fn clickLabel(self: *SpaceUi, label: []const u8) !void {
        const rect = labelRect(&self.tester, label, 0) orelse return error.MissingButton;
        self.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.tester.settle(0.05);
    }

    fn has(self: *SpaceUi, text: []const u8) bool {
        return self.tester.hasText(text);
    }

    fn waitRequest(self: *SpaceUi, needle: []const u8) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (self.hub.saw(needle)) return;
            try std.Io.sleep(self.state.io, .fromMilliseconds(15), .awake);
        }
        return error.RequestTimeout;
    }

    fn railRect(self: *SpaceUi, label: []const u8) ?ui.Rect {
        for (self.tester.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, label)) return self.tester.ctx.rects.get(item.id);
        }
        return null;
    }

    fn railStyle(self: *SpaceUi, label: []const u8) !@TypeOf(self.tester.ctx.nodes.items[0].style) {
        for (self.tester.ctx.a11y_items.items) |item| {
            if (!std.mem.eql(u8, item.label, label)) continue;
            for (self.tester.ctx.nodes.items) |node| if (node.id == item.id) return node.style;
        }
        return error.MissingButton;
    }

    fn home(self: *SpaceUi) void {
        // The first item of the rail has an icon and no text.
        self.tester.click(28, 30);
        self.tester.settle(0.05);
    }

    /// The page of the Space.
    fn details(self: *SpaceUi) !void {
        // Unless the open room is in it, the rail goes there by itself.
        try self.click("A");
        if (self.state.workspace.main_view != .space_overview) try self.click("A");
        try std.testing.expectEqual(.space_overview, self.state.workspace.main_view);
    }

    fn explore(self: *SpaceUi) void {
        self.state.workspace.main_view = .space_overview;
        self.tester.ctx.changed = true;
        self.tester.settle(0.2);
    }
};

test "a Space is not a room, its rail item filters nested rooms, and leaving it returns to Home" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    try std.testing.expect(s.has("General") and s.has("Deep"));
    try std.testing.expect(!s.has("Acme") and !s.has("Team"));
    // An invite to a Space is on the rail, with the other Spaces.
    try std.testing.expect(!s.has("Space") and s.has("Direct message") and s.has("!"));
    // Only the outer Space is on the rail, under its title for screen readers.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var elements: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&s.tester.ctx, arena.allocator(), &elements);
    var acme: usize = 0;
    for (elements.items) |element| {
        if (element.role == .button and std.mem.eql(u8, element.label, "Acme")) acme += 1;
        try std.testing.expect(!std.mem.eql(u8, element.label, "Team"));
    }
    try std.testing.expectEqual(1, acme);

    // Keyboard: the second focus stop, after Home.
    s.tester.key(.tab);
    s.tester.key(.tab);
    s.tester.key(.enter);
    s.tester.settle(0.2);
    try std.testing.expect(s.state.workspace.space_id != null);
    try std.testing.expect(s.has("Deep") and !s.has("Loose"));
    // Syncs keep the selection.
    s.tester.settle(1);
    try std.testing.expect(!s.has("Loose"));
    s.home();
    try s.wait("Loose");

    try s.click("A");
    try std.testing.expect(!s.has("Loose"));
    s.hub.left.store(true, .release);
    try s.wait("Loose");
    try std.testing.expectEqual(null, s.state.workspace.space_id);
}

test "no Space looks selected once it was left, in whichever way" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    const accent = s.tester.ctx.theme.accent;
    const Way = enum { home, back, escape, direct };
    for (std.enums.values(Way)) |way| {
        try s.details();
        s.tester.moveTo(600, 5);
        s.tester.settle(0.3);
        try std.testing.expectApproxEqAbs(accent.r, (try s.railStyle("Acme")).background.?.r, 0.01);
        switch (way) {
            .home => s.home(),
            .back => try s.clickLabel("Back to timeline"),
            .escape => _ = s.tester.shortcut(.{ .key = ui.Shortcut.escape }),
            .direct => {
                const rect = s.railRect("Direct messages").?;
                s.tester.click(rect.x + 18, rect.y + 18);
            },
        }
        s.tester.moveTo(600, 5);
        s.tester.settle(0.3);
        const style = try s.railStyle("Acme");
        try std.testing.expect(@abs(style.background.?.r - accent.r) > 0.1);
        // Neither the ring that only the keyboard needs.
        try std.testing.expectEqual(1, style.border_width);
        try std.testing.expectEqual(null, s.state.workspace.space_id);
        s.state.workspace.room_filter = .all;
    }
}

test "a Space lists unjoined rooms, joins through their via servers, knocks, and loads more" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    try s.details();
    try s.wait("Open lab");
    try std.testing.expect(s.has("Knock room") and s.has("Closed room") and s.has("Invite only"));
    try std.testing.expect(s.has("first line") and !s.has("first line\nsecond line"));

    try s.click("Join");
    try s.waitRequest("/join/%21lab%3Avia.test?via=via.test");
    try s.click("Request to join");
    try s.waitRequest("/knock/%21knock%3Amatrix.test");
    try s.wait("Request sent");

    // An empty page with a token is not the end.
    try s.click("Load more");
    try s.waitRequest("from=h2");
    try s.click("Load more");
    try s.waitRequest("from=h3");
    try s.wait("Later room");
    try std.testing.expect(!s.has("Load more"));

    try std.testing.expect(!s.has("Open"));
    try s.clickLabel("Open General");
    try std.testing.expectEqual(.timeline, s.state.workspace.main_view);
}

test "a failed Space listing can be retried, and a late one is ignored" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    s.hub.fail.store(true, .release);
    try s.details();
    try s.wait("Could not load rooms: server error");
    s.hub.fail.store(false, .release);
    try s.click("Retry");
    try s.wait("Open lab");

    s.home();
    s.hub.hold.store(true, .release);
    const before = s.hub.listings.load(.acquire);
    try s.details();
    try waitCount(&s.state, &s.tester, &s.hub.listings, before + 1);
    try s.wait("Loading rooms…");
    s.home();
    s.explore();
    // The work step that runs has the late listing, which `hasPendingActions` no longer counts.
    const worker = &s.state.workspace.worker;
    try std.testing.expect(worker.active_job == .work);
    s.hub.hold.store(false, .release);
    for (0..4000) |_| {
        s.tester.settle(0.05);
        if (!worker.hasPendingActions() and worker.active_job != .work) break;
        try std.Io.sleep(s.state.io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    s.tester.settle(0.5);
    try std.testing.expect(!s.has("Open lab"));
    try std.testing.expectEqual(0, s.state.workspace.spaces.listing.rooms.items.len);
    try std.testing.expect(s.has("Explore public rooms"));
}

test "public rooms are searched on a named server, paged, and joined through it" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    s.explore();
    s.state.workspace.spaces.search.set("zig");
    s.state.workspace.spaces.server.set("other.test");
    try s.click("Search");
    try s.wait("Zig public");
    try std.testing.expect(s.hub.saw("/publicRooms?server=other.test {\"limit\":50,\"filter\":{\"generic_search_term\":\"zig\"}}"));
    // Editing the fields does not change the search being paged.
    s.state.workspace.spaces.search.set("other");
    try s.click("Load more");
    try s.wait("Second public");
    try std.testing.expect(s.hub.saw("{\"limit\":50,\"since\":\"p2\",\"filter\":{\"generic_search_term\":\"zig\"}}"));
    try s.click("Join");
    try s.waitRequest("/join/%21z%3Aother.test?via=other.test");
}

test "a Space is created without encryption, and sign-out forgets the selected one" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    try s.clickLabel("New Space");
    s.tester.typeText("Guild");
    try s.click("Create Space");
    try s.waitRequest("\"creation_content\":{\"type\":\"m.space\"}");
    try std.testing.expect(!s.hub.saw("m.room.encryption"));
    // The sync never brings this one, and the user need not wait for it.
    s.tester.settle(0.5);
    try std.testing.expect(s.has("Creating…"));
    _ = s.tester.shortcut(.{ .key = ui.Shortcut.escape });
    s.tester.settle(0.1);
    try std.testing.expect(!s.has("New Space"));

    try s.click("A");
    try std.testing.expect(s.state.workspace.space_id != null);
    try clickSignOut(&s.tester);
    try s.wait("Sign in");
    try std.testing.expectEqual(null, s.state.workspace.space_id);
}

test "a notice of success goes by itself, and one of a failure stays until its screen is left" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    try s.details();
    try s.click("Join");
    try s.wait("Joined room");
    s.tester.time += 3;
    s.tester.settle(0.05);
    try std.testing.expect(s.has("Joined room"));
    s.tester.time += 3;
    s.tester.settle(0.05);
    try std.testing.expect(!s.has("Joined room"));

    s.hub.refuse.store(true, .release);
    s.home();
    s.explore();
    try s.click("Search");
    try s.click("Join");
    // Once as the notice, and once in the row of the room.
    try s.wait("Action failed: not allowed");
    s.tester.time += 600;
    s.tester.settle(0.05);
    try std.testing.expectEqual(2, countText(&s.tester, "Action failed: not allowed"));
    try s.clickLabel("Back to timeline");
    s.explore();
    try std.testing.expect(countText(&s.tester, "Action failed: not allowed") < 2);
}

test "a lock marks what is encrypted, and nothing says that a room is not" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1300, .height = 720 });
    defer tester.deinit();
    state.workspace.side_panel_open = true;
    tester.settle(0.2);
    try std.testing.expect(labelRect(&tester, "Encrypted", main_area) == null);
    try std.testing.expect(!tester.hasText("Unencrypted"));
    // Its row in the list stays one button.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var elements: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&tester.ctx, arena.allocator(), &elements);
    for (elements.items) |element| {
        if (element.role == .button and std.mem.find(u8, element.label, "Engineering") != null) {
            try std.testing.expect(std.mem.find(u8, element.label, "Encrypted") != null);
            break;
        }
    } else return error.MissingRow;

    try tester.clickText("Engineering");
    tester.settle(0.2);
    try std.testing.expect(textRect(&tester, "Encrypted", main_area) == null);
    try std.testing.expect(labelRect(&tester, "Encrypted", main_area) != null);
    // The panel has one too.
    try std.testing.expect(labelRect(&tester, "Encrypted", 1300 - design.space.thread_panel) != null);

    state.workspace.main_view = .space_overview;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(textRect(&tester, "Encrypted", main_area) == null and !tester.hasText("Unencrypted"));
    // Space Overview omits the standalone padlock icon while keeping ", Encrypted" in the row button label.
    try std.testing.expect(labelRect(&tester, "Encrypted", main_area) == null);
    elements.clearRetainingCapacity();
    try ui.access.tree(&tester.ctx, arena.allocator(), &elements);
    for (elements.items) |element| {
        if (element.role == .button and element.rect.x >= main_area and std.mem.find(u8, element.label, "Engineering") != null) {
            try std.testing.expect(std.mem.find(u8, element.label, "Encrypted") != null);
            break;
        }
    } else return error.MissingRow;
}

test "the bell opens what is new in all rooms, mentions first, and an entry opens its room" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    state.workspace.room_filter = .direct;
    tester.settle(0.2);
    try clickRect(&tester, labelRect(&tester, "Notifications", 0));
    const mention = textRect(&tester, "Zatrix design", main_area) orelse return error.MissingEntry;
    const unread = textRect(&tester, "Morgan", main_area) orelse return error.MissingEntry;
    try std.testing.expect(mention.y < unread.y);
    try std.testing.expect(textRect(&tester, "General", main_area) == null);
    // The list beside it is as the user left it.
    try std.testing.expectEqual(.direct, state.workspace.room_filter);
    for (tester.ctx.a11y_items.items) |item| {
        if (std.mem.eql(u8, item.label, "Notifications")) try std.testing.expect(item.selected);
    }

    try clickRect(&tester, unread);
    try std.testing.expectEqual(.timeline, state.workspace.main_view);
    try std.testing.expectEqualStrings("m", state.workspace.selected.?);

    // By keyboard too: from the back arrow to the first entry.
    try clickRect(&tester, labelRect(&tester, "Notifications", 0));
    const back = labelRect(&tester, "Back to timeline", main_area).?;
    tester.down(back.x + 5, back.y + 5);
    tester.move(600, 700);
    tester.up();
    tester.key(.tab);
    tester.key(.enter);
    tester.settle(0.2);
    try std.testing.expectEqual(.timeline, state.workspace.main_view);
    try std.testing.expectEqualStrings("design", state.workspace.selected.?);

    // The room that is open already stays as it is.
    state.workspace.setActiveThreadRoot("$s1");
    try clickRect(&tester, labelRect(&tester, "Notifications", 0));
    try clickRect(&tester, textRect(&tester, "Zatrix design", main_area));
    try std.testing.expectEqual(.timeline, state.workspace.main_view);
    try std.testing.expectEqualStrings("$s1", state.workspace.active_thread_root.?);
}

fn pressLabel(tester: *ui.Tester, label: []const u8) !void {
    for (0..60) |_| {
        tester.key(.tab);
        for (tester.ctx.a11y_items.items) |item| if (item.id == tester.ctx.focus and std.mem.eql(u8, item.label, label)) {
            tester.key(.enter);
            tester.settle(0.2);
            return;
        };
    }
    return error.NotReachable;
}

test "the icon buttons of the narrow layout have names and work by keyboard" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 375, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    try pressLabel(&tester, "Notifications");
    try std.testing.expect(tester.hasText("Mentions") and !tester.hasText("Direct messages"));
    try pressLabel(&tester, "Back");
    try std.testing.expect(tester.hasText("Direct messages"));
}

test "encrypted media in the side panel does not repeat a per-item lock" {
    const ImageCache = @import("ui/ImageCache.zig");
    const Scene = struct {
        files: @import("ui/MediaFiles.zig") = .{},
        cache: ImageCache = .{},
        playback: @import("ui/Playback.zig") = .{},
        messages: [1]Inbox.Message,

        fn view(self: *@This(), c: *ui.Context) void {
            self.cache.poll();
            _ = self.files.viewPanel(c, design.presets[0], &self.messages, .none, &self.cache, &self.playback, &.{}, false);
        }
    };
    var url = "mxc://matrix.test/sealed".*;
    const source: matrix.media_events.Source = .{ .encrypted = .{ .url = &url, .key = @splat(1), .iv = @splat(2), .sha256 = @splat(3) } };
    var scene: Scene = .{ .messages = .{.{ .sender = "@bob:matrix.test", .time = "10:00", .body = "a.png", .media = .{ .msgtype = .image, .body = "a.png", .source = source } }} };
    defer scene.cache.deinit();
    defer scene.playback.deinit();
    var px: [16 * 16 * 4]u8 = @splat(255);
    const png = try ui.png.encode(gpa, .{ .bytes = &px, .width = 16, .height = 16 });
    defer gpa.free(png);
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 400, .height = 400 });
    defer tester.deinit();
    tester.settle(0.1);
    try std.testing.expect(labelRect(&tester, "Encrypted", 0) == null);
    try std.testing.expect(tester.hasText("Load preview"));
    var key: [256]u8 = undefined;
    try std.testing.expect(scene.cache.put(ImageCache.sourceKey(&key, source).?, png, "image/png"));
    tester.ctx.changed = true;
    for (0..4000) |_| {
        tester.settle(0.1);
        if (pictureRect(&tester, png, false) != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expect(labelRect(&tester, "Encrypted", 0) == null);
    try std.testing.expect(!tester.hasText("Load preview") and tester.hasText("Save"));
}

test "the notifications view shows invites and answers them" {
    var s: SpaceUi = .{};
    try s.start();
    defer s.deinit();
    try clickRect(&s.tester, labelRect(&s.tester, "Notifications", 0));
    try std.testing.expect(!s.has("You're all caught up"));
    try clickRect(&s.tester, textRect(&s.tester, "Accept", main_area));
    try s.waitRequest("/join/");
}

test "the connection page is off the rail, and shows a way to it when something is wrong" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    const purpose = "Whether this device reaches your homeserver, can open its encryption keys and has sent your messages.";
    try std.testing.expect(labelRect(&tester, "Connection", 0) == null);
    try std.testing.expect(!tester.hasText("Connection details"));

    state.workspace.settings.is_open = true;
    state.workspace.settings.tab = .account;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try tester.clickText("Connection");
    tester.settle(0.2);
    try std.testing.expectEqual(.connection, state.workspace.settings.tab);
    try std.testing.expect(tester.hasText(purpose));

    state.workspace.settings.is_open = false;
    state.workspace.settings.tab = .appearance;
    _ = tester.shortcut(.{ .key = 'p', .cmd = true, .shift = true });
    tester.settle(0.2);
    try tester.clickText("Open connection status");
    tester.settle(0.2);
    try std.testing.expect(state.workspace.settings.is_open and state.workspace.settings.tab == .connection);
    try std.testing.expect(tester.hasText(purpose));

    for ([_]f32{ 1040, 375 }) |width| for ([_]bool{ true, false }) |offline| {
        tester.resize(width, 720);
        state.workspace.worker.offline = offline;
        state.workspace.worker.outbox_failure = if (offline) null else .{ .kind = .server };
        state.workspace.settings.is_open = false;
        state.workspace.settings.tab = .appearance;
        state.workspace.main_view = .timeline;
        tester.ctx.changed = true;
        tester.settle(0.2);
        try tester.clickText("Connection details");
        tester.settle(0.2);
        try std.testing.expect(state.workspace.settings.is_open and state.workspace.settings.tab == .connection);
        try std.testing.expect(tester.hasText(purpose));
    };
}

test "sign-in screen header stays clean, password reveal scrubs undo, and locked keyring shows card" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    state.user.set("@alex:zatrix.dev");
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);

    try std.testing.expect(!tester.hasText("Mono") and !tester.hasText("UI components"));

    // Password reveal toggles masking while NanoUI keeps no undo history.
    try tester.clickText("Enter password");
    tester.typeText("synthetic-secret");
    tester.settle(0.1);
    try std.testing.expect(!tester.hasText("synthetic-secret"));
    try tester.clickText("Show");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("synthetic-secret"));
    try std.testing.expect(tester.hasText("Hide"));
    // There is nothing to undo, also while revealed.
    _ = tester.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqualStrings("synthetic-secret", state.password.text());
    // Switching to registration re-masks and clears the password.
    try tester.clickText("Create account");
    tester.settle(0.2);
    try std.testing.expect(state.password.text().len == 0);
    try std.testing.expect(tester.hasText("Show"));

    // Locked keyring renders the session-recovery card with Retry keyring.
    state.store_state = .read_failed;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Keyring locked"));
    try std.testing.expect(tester.hasText("Retry keyring"));
}

test "a password has no undo history, masked or revealed" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Enter password");
    for ([_]bool{ false, true }) |revealed| {
        if (revealed) {
            try tester.clickText("Show");
            state.password.focus();
            tester.settle(0.2);
        }
        tester.typeText("synthetic");
        tester.settle(0.1);
        const edit = tester.ctx.edits.getPtr(state.password.last_id) orelse return error.MissingField;
        for (edit.undo.snaps) |snap| try std.testing.expectEqual(0, snap.bytes.len);
        const before = state.password.text().len;
        _ = tester.shortcut(.{ .key = 'z', .cmd = true });
        try std.testing.expectEqual(before, state.password.text().len);
    }
}

test "the sidebar, a chosen Space and the settings show what they are for" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1080, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);

    // Sidebar user dock shows localpart, status, and actions without footer clutter.
    try std.testing.expect(tester.hasText("alex") and tester.hasText("Preview"));
    try std.testing.expect(hasAccount(&tester, "@alex:example.org"));
    try std.testing.expect(!tester.hasText("Ctrl+Shift+P · Commands"));
    try std.testing.expect(labelRect(&tester, "Next theme", 56) != null);
    try std.testing.expect(labelRect(&tester, "Settings (Ctrl+,)", 56) != null);
    // Rail bottom has no duplicated theme or settings buttons.
    const theme_rect = labelRect(&tester, "Next theme", 0).?;
    try std.testing.expect(theme_rect.x >= design.space.rail);
    // Clicking the account dock opens the card of the user, which leads to Settings → Account. Settings nav has Exit preview.
    try clickRect(&tester, labelRect(&tester, "Account, alex, Preview", 56));
    try std.testing.expect(!state.workspace.settings.is_open and tester.hasText("@alex:example.org"));
    try tester.clickText("Edit profile");
    tester.settle(0.2);
    try std.testing.expect(state.workspace.settings.is_open);
    try std.testing.expectEqual(@import("ui/Settings.zig").Tab.account, state.workspace.settings.tab);
    try std.testing.expect(tester.hasText("Exit preview"));
    try tester.clickText("Appearance");
    tester.settle(0.2);
    try tester.clickText("Close");
    tester.settle(0.2);

    // Selected Space view shows the identity banner with monogram and room count.
    try tester.clickText("ZC");
    tester.settle(0.2);
    try clickRect(&tester, labelRect(&tester, "Space overview", 0));
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Rooms in this Space"));
    try std.testing.expect(tester.hasText("Rooms"));

    // Settings Appearance live preview includes the unread divider and composer bar.
    state.workspace.settings.is_open = true;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("NEW"));
    try std.testing.expect(tester.hasText("Message #general…"));

    // Encrypted rooms have a choice of their own, which is off.
    try tester.clickText("Privacy");
    tester.settle(0.2);
    try std.testing.expect(state.workspace.settings.show_link_previews and !state.workspace.settings.encrypted_link_previews);
    try std.testing.expect(tester.hasText("Link previews in encrypted rooms"));
    try tester.clickText("Link previews");
    tester.settle(0.2);
    try std.testing.expect(!state.workspace.settings.show_link_previews and !tester.hasText("Link previews in encrypted rooms"));
}

test "room header toggles stay clickable with the side panel open and opening a Space clears direct filter" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1120, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);

    for ([_]f32{ 780, 1040, 1120 }) |w| {
        tester.resize(w, 720);
        state.workspace.side_panel_open = true;
        state.workspace.side_panel_tab = .details;
        tester.ctx.changed = true;
        tester.settle(0.1);
        try clickRect(&tester, labelRect(&tester, "Side panel", 0));
        try std.testing.expect(!state.workspace.side_panel_open);

        try headerEntry(&tester, "Media and files");
        if (w < 860) {
            try std.testing.expectEqual(@import("Workspace.zig").MainView.media_files, state.workspace.main_view);
            try clickRect(&tester, labelRect(&tester, "Back to timeline", 0));
        } else {
            try std.testing.expect(state.workspace.side_panel_open and state.workspace.side_panel_tab == .files);
            try headerEntry(&tester, "Media and files");
            try std.testing.expect(!state.workspace.side_panel_open);
        }
    }

    // Opening a Space from Home resets an active direct-message filter.
    try clickRect(&tester, labelRect(&tester, "Direct messages", 0));
    try std.testing.expectEqual(@import("Workspace.zig").RoomFilter.direct, state.workspace.room_filter);
    state.workspace.main_view = .home;
    tester.ctx.changed = true;
    tester.settle(0.1);
    tester.resize(1120, 1400);
    tester.settle(0.1);
    try tester.clickText("5 rooms of yours");
    tester.settle(0.1);
    try std.testing.expectEqual(@import("Workspace.zig").RoomFilter.all, state.workspace.room_filter);
}
